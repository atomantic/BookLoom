import Foundation
import XCTest
@testable import BookLoom

final class BookCoverCacheManualTests: XCTestCase {
    private var tempRoot: URL!
    private var tempManualRoot: URL!
    private var cache: BookCoverCache!

    override func setUp() {
        super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookCoverCacheTests-\(UUID().uuidString)", isDirectory: true)
        tempRoot = base.appendingPathComponent("remote", isDirectory: true)
        tempManualRoot = base.appendingPathComponent("manual", isDirectory: true)
        cache = BookCoverCache(rootURL: tempRoot, manualRootURL: tempManualRoot)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot.deletingLastPathComponent())
        super.tearDown()
    }

    func test_isAllowedRemoteCoverURL_acceptsCoverCDNs() {
        let allowed = [
            "https://covers.openlibrary.org/b/id/123-L.jpg?default=false",
            "https://books.google.com/books/content?id=abc",
            "https://lh3.googleusercontent.com/cover",
            "https://i.gr-assets.com/images/cover.jpg",
            "https://images-na.ssl-images-amazon.com/images/cover.jpg",
            "https://m.media-amazon.com/images/S/compressed.photo.goodreads.com/books/1.jpg",
            "https://www.goodreads.com/cover.jpg",
            "HTTPS://Covers.OpenLibrary.org/b/id/123-L.jpg"
        ]
        for value in allowed {
            XCTAssertTrue(BookCoverCache.isAllowedRemoteCoverURL(URL(string: value)!), value)
        }
    }

    func test_isAllowedRemoteCoverURL_rejectsEverythingElse() {
        let rejected = [
            "http://covers.openlibrary.org/b/id/123-L.jpg",
            "file:///dev/zero",
            "data:image/png;base64,AAAA",
            "bookloom://manual-cover/abc",
            "https://localhost/cover.jpg",
            "https://printer.local/cover.jpg",
            "https://127.0.0.1/cover.jpg",
            "https://192.168.1.1/cover.jpg",
            "https://[::1]/cover.jpg",
            "https://user@covers.openlibrary.org/cover.jpg",
            "https://user:secret@covers.openlibrary.org/cover.jpg",
            "https://example.com/cover.jpg",
            "https://evilgoodreads.com/cover.jpg",
            "https://goodreads.com.example.com/cover.jpg",
            "https://example.com%2F.goodreads.com/cover.jpg",
            "https://archive.org/download/upload.jpg",
            "https://ia800000.us.archive.org/upload.jpg"
        ]
        for value in rejected {
            XCTAssertFalse(BookCoverCache.isAllowedRemoteCoverURL(URL(string: value)!), value)
        }
    }

    func test_coverImageURL_dropsDisallowedStoredURLs() {
        let disallowed = "https://192.168.1.1/cover.jpg"
        XCTAssertNil(BookSubmission(coverURL: disallowed).coverImageURL)
        XCTAssertNil(LibraryBook(coverURL: disallowed).coverImageURL)

        let manual = BookCoverCache.manualCoverURL(identifier: "abc", version: 1)
        XCTAssertEqual(BookSubmission(coverURL: manual.absoluteString).coverImageURL, manual)
        XCTAssertEqual(LibraryBook(coverURL: manual.absoluteString).coverImageURL, manual)
    }

    func test_data_rejectsDisallowedURLWithoutNetworking() async {
        CoverStubProtocol.reset(["https://example.com/cover.jpg": .body(Data([1]))])

        let result = await cache.data(for: URL(string: "https://example.com/cover.jpg")!, urlSession: .coverStub)

        XCTAssertNil(result)
        XCTAssertEqual(CoverStubProtocol.requestedURLs, [])
    }

    func test_data_followsOpenLibraryRedirectChainToInternetArchive() async {
        let start = "https://covers.openlibrary.org/b/id/284259-L.jpg?default=false"
        let middle = "https://archive.org/download/olcovers28/284259-L.jpg"
        let end = "https://ia803102.us.archive.org/view_archive.php?file=284259-L.jpg"
        let bytes = Data(repeating: 0x42, count: 2048)
        CoverStubProtocol.reset([start: .redirect(middle), middle: .redirect(end), end: .body(bytes)])

        let result = await cache.data(for: URL(string: start)!, urlSession: .coverStub)

        XCTAssertEqual(result, bytes)
        XCTAssertEqual(CoverStubProtocol.requestedURLs, [start, middle, end])
    }

    func test_data_blocksDisallowedRedirects() async {
        let start = "https://covers.openlibrary.org/b/id/1-L.jpg"
        let targets = [
            "http://archive.org/cover.jpg",
            "https://127.0.0.1/cover.jpg",
            "https://example.com/cover.jpg",
            "https://user@archive.org/cover.jpg",
            "https://evilarchive.org/cover.jpg"
        ]
        for target in targets {
            CoverStubProtocol.reset([start: .redirect(target), target: .body(Data([1]))])

            let result = await cache.data(for: URL(string: start)!, urlSession: .coverStub)

            XCTAssertNil(result, target)
            XCTAssertEqual(CoverStubProtocol.requestedURLs, [start], target)
        }
    }

    func test_data_acceptsResponseExactlyAtByteCap() async {
        let url = "https://m.media-amazon.com/at-cap.jpg"
        let bytes = Data(repeating: 0x01, count: 700 * 1024)
        CoverStubProtocol.reset([url: .body(bytes)])

        let result = await cache.data(for: URL(string: url)!, urlSession: .coverStub)

        XCTAssertEqual(result, bytes)
    }

    // The two oversized stubs never finish loading, so only an early abort can
    // return before the session's request timeout.
    func test_data_rejectsOversizedContentLengthBeforeReadingBody() async {
        // A first chunk is needed for the loading system to surface the response.
        await assertAbortsEarly(.unfinished(Data(count: 1024), contentLength: 50 * 1024 * 1024))
    }

    func test_data_abortsUnknownLengthStreamPastByteCap() async {
        await assertAbortsEarly(.unfinished(Data(repeating: 0, count: 700 * 1024 + 1), contentLength: nil))
    }

    private func assertAbortsEarly(_ stub: CoverStubProtocol.Stub, line: UInt = #line) async {
        let url = URL(string: "https://m.media-amazon.com/huge.jpg")!
        CoverStubProtocol.reset([url.absoluteString: stub])
        let start = Date()

        let result = await cache.data(for: url, urlSession: .coverStub)

        XCTAssertNil(result, line: line)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20, line: line)
        let cached = await cache.cachedData(for: url)
        XCTAssertNil(cached, line: line)
    }

    func test_manualCoverURL_buildsExpectedSyntheticURL() {
        let url = BookCoverCache.manualCoverURL(identifier: "ABC-123")
        XCTAssertEqual(url.scheme, "bookloom")
        XCTAssertEqual(url.host, "manual-cover")
        XCTAssertEqual(url.lastPathComponent, "ABC-123")
        XCTAssertTrue(BookCoverCache.isManualCoverURL(url))
    }

    func test_manualCoverURL_sanitizesPathComponents() {
        let url = BookCoverCache.manualCoverURL(identifier: "../../etc/passwd")
        XCTAssertTrue(BookCoverCache.isManualCoverURL(url))
        XCTAssertFalse(url.path.contains("/etc/"))
    }

    func test_isManualCoverURL_rejectsRemoteURLs() {
        let remote = URL(string: "https://covers.openlibrary.org/b/id/123-L.jpg")!
        XCTAssertFalse(BookCoverCache.isManualCoverURL(remote))
    }

    func test_storeManual_persistsBytesAndReturnsSyntheticURL() async {
        let bytes = Data(repeating: 0xAB, count: 1024)
        let returned = await cache.storeManual(data: bytes, identifier: "submission-1")
        XCTAssertNotNil(returned)
        XCTAssertEqual(returned?.scheme, "bookloom")

        let retrieved = await cache.cachedData(for: returned!)
        XCTAssertEqual(retrieved, bytes)
    }

    func test_storeManual_replacementYieldsDistinctURLButResolvesToNewBytes() async {
        let first = Data(repeating: 0x11, count: 1024)
        let firstURL = await cache.storeManual(data: first, identifier: "submission-replace")
        XCTAssertNotNil(firstURL)

        let second = Data(repeating: 0x22, count: 2048)
        let secondURL = await cache.storeManual(data: second, identifier: "submission-replace")
        XCTAssertNotNil(secondURL)

        // Distinct URL strings force BookCoverTile's .task(id:) to reload.
        XCTAssertNotEqual(firstURL!.absoluteString, secondURL!.absoluteString)
        // Both resolve to the same on-disk file, now holding the replacement bytes.
        XCTAssertEqual(firstURL!.lastPathComponent, secondURL!.lastPathComponent)
        let retrieved = await cache.cachedData(for: secondURL!)
        XCTAssertEqual(retrieved, second)
    }

    func test_storeManual_rejectsTooLargeData() async {
        let oversized = Data(repeating: 0x00, count: 800 * 1024)
        let returned = await cache.storeManual(data: oversized, identifier: "submission-2")
        XCTAssertNil(returned)
    }

    func test_storeManual_rejectsEmptyData() async {
        let returned = await cache.storeManual(data: Data(), identifier: "submission-3")
        XCTAssertNil(returned)
    }

    func test_removeManual_removesPersistedBytes() async {
        let bytes = Data(repeating: 0xCC, count: 2048)
        let url = await cache.storeManual(data: bytes, identifier: "submission-4")
        XCTAssertNotNil(url)

        await cache.removeManual(identifier: "submission-4")

        let retrieved = await cache.cachedData(for: url!)
        XCTAssertNil(retrieved)
    }

    func test_data_returnsNilForMissingManualCoverWithoutNetworking() async {
        let url = BookCoverCache.manualCoverURL(identifier: "never-stored")
        let result = await cache.data(for: url)
        XCTAssertNil(result)
    }

    func test_data_returnsStoredBytesForManualCover() async {
        let bytes = Data(repeating: 0x10, count: 4096)
        let url = await cache.storeManual(data: bytes, identifier: "submission-5")
        XCTAssertNotNil(url)

        let result = await cache.data(for: url!)
        XCTAssertEqual(result, bytes)
    }

    func test_purgeAll_clearsManualAndRemoteRoots() async {
        let manualURL = await cache.storeManual(data: Data(repeating: 1, count: 64), identifier: "submission-6")
        XCTAssertNotNil(manualURL)

        await cache.purgeAll()

        let result = await cache.cachedData(for: manualURL!)
        XCTAssertNil(result)
    }
}

private final class CoverStubProtocol: URLProtocol {
    enum Stub {
        case body(Data)
        case redirect(String)
        case unfinished(Data, contentLength: Int?)
    }

    nonisolated(unsafe) private static var stubs: [String: Stub] = [:]
    nonisolated(unsafe) private(set) static var requestedURLs: [String] = []

    static func reset(_ stubs: [String: Stub]) {
        self.stubs = stubs
        requestedURLs = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let stub = Self.stubs[url.absoluteString] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requestedURLs.append(url.absoluteString)

        switch stub {
        case .body(let data):
            respond(url: url, status: 200, headers: [:])
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
        case .unfinished(let data, let contentLength):
            respond(url: url, status: 200, headers: contentLength.map { ["Content-Length": "\($0)"] } ?? [:])
            client?.urlProtocol(self, didLoad: data)
        }
    }

    private func respond(url: URL, status: Int, headers: [String: String]) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers.merging(["Content-Type": "image/jpeg"]) { current, _ in current }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() {}
}

private extension URLSession {
    static var coverStub: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverStubProtocol.self]
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }
}

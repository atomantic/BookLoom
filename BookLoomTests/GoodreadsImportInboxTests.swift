import Foundation
import XCTest
@testable import BookLoom

@MainActor
final class GoodreadsImportInboxTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "GoodreadsImportInboxTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func test_pendingMirrorsSharedInboxOnInit() {
        let url = URL(string: "https://www.goodreads.com/book/show/1")!
        SharedImportInbox.enqueue(url, defaults: defaults)

        let inbox = GoodreadsImportInbox(defaults: defaults)

        XCTAssertEqual(inbox.pending.map(\.url), [url])
    }

    func test_refreshPicksUpExternalShareAfterInit() {
        let url = URL(string: "https://www.goodreads.com/book/show/99")!
        let inbox = GoodreadsImportInbox(defaults: defaults)
        XCTAssertTrue(inbox.pending.isEmpty)

        SharedImportInbox.enqueue(url, defaults: defaults)
        inbox.refresh()

        XCTAssertEqual(inbox.pending.map(\.url), [url])
    }

    func test_resetClearsPendingPresentationAndSessionState() {
        let first = URL(string: "https://www.goodreads.com/book/show/9901")!
        let second = URL(string: "https://www.goodreads.com/book/show/9902")!
        SharedImportInbox.enqueue(first, defaults: defaults)
        SharedImportInbox.enqueue(second, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.presentNextIfNeeded()
        XCTAssertEqual(inbox.presentedItem?.url, first)
        inbox.dismiss(saved: false)
        XCTAssertNil(inbox.presentedItem)
        inbox.presentNextIfNeeded()
        XCTAssertEqual(inbox.presentedItem?.url, second, "The dismissed first item is skipped for this session")

        inbox.reset()

        XCTAssertTrue(inbox.pending.isEmpty)
        XCTAssertNil(inbox.presentedItem)
        inbox.refresh()
        XCTAssertEqual(inbox.pending.map(\.url), [first, second], "Reset clears in-memory session state; persisted imports are cleared separately by data reset")
        inbox.presentNextIfNeeded()
        XCTAssertEqual(inbox.presentedItem?.url, first, "Reset clears the skipped URL set so a still-persisted item can be presented again")
    }

    func test_dismissWithSavedTrueRemovesURLFromQueue() {
        let url = URL(string: "https://www.goodreads.com/book/show/42")!
        SharedImportInbox.enqueue(url, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.present(url)

        inbox.dismiss(saved: true)

        XCTAssertNil(inbox.presentedItem)
        XCTAssertEqual(SharedImportInbox.pendingCount(defaults: defaults), 0)
    }

    func test_dismissWithSavedFalseKeepsURLInQueue() {
        let url = URL(string: "https://www.goodreads.com/book/show/77")!
        SharedImportInbox.enqueue(url, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.present(url)

        inbox.dismiss(saved: false)

        XCTAssertNil(inbox.presentedItem)
        XCTAssertEqual(SharedImportInbox.pendingCount(defaults: defaults), 1, "Cancelled imports must remain in the inbox so users can return to them")
    }

    func test_presentNextIfNeededDoesNotLoopOnClosedURL() {
        let first = URL(string: "https://www.goodreads.com/book/show/1")!
        let second = URL(string: "https://www.goodreads.com/book/show/2")!
        SharedImportInbox.enqueue(first, defaults: defaults)
        SharedImportInbox.enqueue(second, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.presentNextIfNeeded()
        XCTAssertEqual(inbox.presentedItem?.url, first)

        inbox.dismiss(saved: false)
        inbox.presentNextIfNeeded()

        XCTAssertEqual(inbox.presentedItem?.url, second, "After closing the first share, auto-pop should advance to the next, not loop on the same URL")
    }

    func test_presentBypassesSkipSetForManualOpen() {
        let url = URL(string: "https://www.goodreads.com/book/show/manual")!
        SharedImportInbox.enqueue(url, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.presentNextIfNeeded()
        inbox.dismiss(saved: false)

        inbox.present(url)
        XCTAssertEqual(inbox.presentedItem?.url, url)
    }

    func test_removeDropsURLFromQueue() {
        let keep = URL(string: "https://www.goodreads.com/book/show/keep")!
        let drop = URL(string: "https://www.goodreads.com/book/show/drop")!
        SharedImportInbox.enqueue(keep, defaults: defaults)
        SharedImportInbox.enqueue(drop, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.remove(drop)

        XCTAssertEqual(SharedImportInbox.peekAll(defaults: defaults).map(\.url), [keep])
        XCTAssertEqual(inbox.pending.map(\.url), [keep])
    }

    func test_presentNextIfNeededSkipsItemsOlderThanAutoPresentWindow() {
        let stale = URL(string: "https://www.goodreads.com/book/show/stale")!
        let staleEnqueuedAt = Date.now.addingTimeInterval(-GoodreadsImportInbox.autoPresentMaxAge - 60)
        SharedImportInbox.enqueue(stale, defaults: defaults, now: staleEnqueuedAt)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.presentNextIfNeeded()

        XCTAssertNil(inbox.presentedItem, "Items shared more than 10 minutes ago should not auto-prompt")
        XCTAssertEqual(inbox.pending.map(\.url), [stale], "Stale items remain on the Shelf, just not auto-presented")
    }

    func test_presentNextIfNeededSurfacesRecentlyEnqueuedItem() {
        let fresh = URL(string: "https://www.goodreads.com/book/show/fresh")!
        SharedImportInbox.enqueue(fresh, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.presentNextIfNeeded()

        XCTAssertEqual(inbox.presentedItem?.url, fresh, "Recently shared items still auto-prompt")
    }

    func test_presentNextIfNeededWalksPastStaleItemsToReachFreshOne() {
        let stale = URL(string: "https://www.goodreads.com/book/show/stale")!
        let fresh = URL(string: "https://www.goodreads.com/book/show/fresh")!
        let staleEnqueuedAt = Date.now.addingTimeInterval(-GoodreadsImportInbox.autoPresentMaxAge - 60)
        SharedImportInbox.enqueue(stale, defaults: defaults, now: staleEnqueuedAt)
        SharedImportInbox.enqueue(fresh, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.presentNextIfNeeded()

        XCTAssertEqual(inbox.presentedItem?.url, fresh, "Auto-pop should skip past stale items and surface a freshly enqueued one")
    }

    func test_stageSubmissionForShelfReturnsNilForNonGoodreadsSubmission() {
        let submission = BookSubmission(title: "Manual Add", externalProvider: "", externalID: "")

        XCTAssertNil(GoodreadsImportInbox.stageSubmissionForShelf(submission))
        XCTAssertFalse(GoodreadsImportInbox.canMoveToShelf(submission))
        XCTAssertEqual(SharedImportInbox.pendingCount(defaults: defaults), 0)
    }

    func test_commitStagedShelfImportRebuildsGoodreadsURLAndCopiesMetadata() throws {
        let submission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "9781635575637",
            bookDescription: "A man lives in an infinite house.",
            publishedYear: 2020,
            coverURL: "https://example.com/cover.jpg",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        let inbox = GoodreadsImportInbox(defaults: defaults)
        let staged = try XCTUnwrap(GoodreadsImportInbox.stageSubmissionForShelf(submission))

        inbox.commitStagedShelfImport(staged)

        let queue = SharedImportInbox.peekAll(defaults: defaults)
        XCTAssertEqual(queue.count, 1)
        let entry = try XCTUnwrap(queue.first)
        XCTAssertEqual(entry.url.absoluteString, "https://www.goodreads.com/book/show/50202953")
        XCTAssertEqual(entry.displayTitle, "Piranesi")
        XCTAssertEqual(entry.displayAuthor, "Susanna Clarke")
        XCTAssertEqual(entry.isbn, "9781635575637")
        XCTAssertEqual(entry.publishedYear, 2020)
        XCTAssertEqual(entry.coverURLString, "https://example.com/cover.jpg")
        XCTAssertTrue(entry.hasResolvedMetadata)
    }

    func test_commitStagedShelfImportDoesNotImmediatelyAutoPrompt() throws {
        let submission = BookSubmission(
            title: "Piranesi",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        let inbox = GoodreadsImportInbox(defaults: defaults)
        let staged = try XCTUnwrap(GoodreadsImportInbox.stageSubmissionForShelf(submission))

        inbox.commitStagedShelfImport(staged)
        inbox.presentNextIfNeeded()

        XCTAssertNil(inbox.presentedItem, "A submission moved to the Shelf is not freshly added — it should not auto-prompt")
    }

    func test_prefetchAllSerializesOverlappingCallsAndUsesEachCallService() async {
        let first = URL(string: "https://www.goodreads.com/book/show/501")!
        let second = URL(string: "https://www.goodreads.com/book/show/502")!
        let firstStarted = expectation(description: "first Goodreads request started")
        let secondStarted = expectation(description: "second Goodreads request started")
        let secondStartedWhileFirstHeld = expectation(description: "second request waits for the first response")
        secondStartedWhileFirstHeld.isInverted = true
        SerialPrefetchURLProtocol.reset(heldURL: first) { request, sessionLabel, firstIsHeld in
            if request.url == first && sessionLabel == "first" { firstStarted.fulfill() }
            if request.url == second && sessionLabel == "second" { secondStarted.fulfill() }
            if request.url == second && firstIsHeld { secondStartedWhileFirstHeld.fulfill() }
        }
        let firstService = makePrefetchService(protocolClass: FirstSerialPrefetchURLProtocol.self)
        let secondService = makePrefetchService(protocolClass: SecondSerialPrefetchURLProtocol.self)
        SharedImportInbox.enqueue(first, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        inbox.prefetchAll(metadataService: firstService)
        await fulfillment(of: [firstStarted], timeout: 2)

        SharedImportInbox.enqueue(second, defaults: defaults)
        inbox.prefetchAll(metadataService: secondService)
        XCTAssertTrue(inbox.isFetching(first), "A running request counts as fetching")
        XCTAssertTrue(inbox.isFetching(second), "A queued request counts as fetching")
        await fulfillment(of: [secondStartedWhileFirstHeld], timeout: 0.1)

        SerialPrefetchURLProtocol.releaseHeldRequests()
        await fulfillment(of: [secondStarted], timeout: 2)

        let snapshot = SerialPrefetchURLProtocol.snapshot()
        XCTAssertEqual(snapshot.maximumConcurrentRequests, 1)
        XCTAssertEqual(snapshot.requestCount, 2)
        XCTAssertEqual(snapshot.requestSessionLabels, ["first", "second"])
    }

    func test_prefetchAllRetriesNetworkAndServerFailures() async throws {
        let url = URL(string: "https://www.goodreads.com/book/show/601")!
        ScriptedPrefetchURLProtocol.reset([
            .offline,
            .page(status: 500, html: ""),
            .page(status: 200, html: #"<meta property="og:title" content="Piranesi">"#)
        ])
        let service = makePrefetchService(protocolClass: ScriptedPrefetchURLProtocol.self)
        SharedImportInbox.enqueue(url, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)

        for attempt in 1...3 {
            inbox.prefetchAll(metadataService: service)
            try await waitForPrefetch(of: url, in: inbox)
            XCTAssertEqual(ScriptedPrefetchURLProtocol.requestCount, attempt)
        }

        XCTAssertEqual(inbox.pending.first?.displayTitle, "Piranesi")
    }

    func test_prefetchAllDoesNotRefetchUnreadablePage() async throws {
        let url = URL(string: "https://www.goodreads.com/book/show/602")!
        ScriptedPrefetchURLProtocol.reset([.page(status: 200, html: "<html></html>")])
        let service = makePrefetchService(protocolClass: ScriptedPrefetchURLProtocol.self)
        SharedImportInbox.enqueue(url, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.prefetchAll(metadataService: service)
        try await waitForPrefetch(of: url, in: inbox)

        inbox.prefetchAll(metadataService: service)

        XCTAssertFalse(inbox.isFetching(url))
        XCTAssertEqual(ScriptedPrefetchURLProtocol.requestCount, 1)
    }

    private func waitForPrefetch(of url: URL, in inbox: GoodreadsImportInbox) async throws {
        let deadline = Date.now.addingTimeInterval(2)
        while inbox.isFetching(url), Date.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(inbox.isFetching(url), "Prefetch did not finish")
    }

    private func makePrefetchService(protocolClass: URLProtocol.Type) -> BookMetadataService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass]
        return BookMetadataService(urlSession: URLSession(configuration: configuration), cache: nil)
    }
}

private class SerialPrefetchURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requestStarted: ((URLRequest, String, Bool) -> Void)?
    nonisolated(unsafe) private static var heldURL: URL?
    nonisolated(unsafe) private static var heldRequests: [SerialPrefetchURLProtocol] = []
    nonisolated(unsafe) private static var activeRequests = 0
    nonisolated(unsafe) private static var maximumConcurrentRequests = 0
    nonisolated(unsafe) private static var requestCount = 0
    nonisolated(unsafe) private static var requestSessionLabels: [String] = []

    struct Snapshot: Sendable {
        let maximumConcurrentRequests: Int
        let requestCount: Int
        let requestSessionLabels: [String]
    }

    class var sessionLabel: String { "shared" }

    static func reset(
        heldURL: URL,
        requestStarted: @escaping (URLRequest, String, Bool) -> Void
    ) {
        lock.lock()
        self.heldURL = heldURL
        heldRequests = []
        self.requestStarted = requestStarted
        activeRequests = 0
        maximumConcurrentRequests = 0
        requestCount = 0
        requestSessionLabels = []
        lock.unlock()
    }

    static func releaseHeldRequests() {
        lock.lock()
        let held = heldRequests
        heldRequests = []
        heldURL = nil
        lock.unlock()
        held.forEach { $0.finishRequest() }
    }

    static func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            maximumConcurrentRequests: maximumConcurrentRequests,
            requestCount: requestCount,
            requestSessionLabels: requestSessionLabels
        )
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.activeRequests += 1
        Self.requestCount += 1
        Self.requestSessionLabels.append(type(of: self).sessionLabel)
        Self.maximumConcurrentRequests = max(Self.maximumConcurrentRequests, Self.activeRequests)
        let shouldHold = request.url == Self.heldURL
        if shouldHold { Self.heldRequests.append(self) }
        let firstIsHeld = !Self.heldRequests.isEmpty
        let requestStarted = Self.requestStarted
        Self.lock.unlock()

        requestStarted?(request, type(of: self).sessionLabel, firstIsHeld)
        if !shouldHold { finishRequest() }
    }

    private func finishRequest() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 502,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)

        Self.lock.lock()
        Self.activeRequests -= 1
        Self.lock.unlock()
    }

    override func stopLoading() {}
}

private final class FirstSerialPrefetchURLProtocol: SerialPrefetchURLProtocol {
    override class var sessionLabel: String { "first" }
}

private final class SecondSerialPrefetchURLProtocol: SerialPrefetchURLProtocol {
    override class var sessionLabel: String { "second" }
}

/// Answers each request with the next scripted reply.
private final class ScriptedPrefetchURLProtocol: URLProtocol {
    enum Reply {
        case offline
        case page(status: Int, html: String)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private static var requests = 0

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    static func reset(_ replies: [Reply]) {
        lock.lock()
        defer { lock.unlock() }
        self.replies = replies
        requests = 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests += 1
        let reply = Self.replies.isEmpty ? .offline : Self.replies.removeFirst()
        Self.lock.unlock()

        switch reply {
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case let .page(status, html):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(html.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

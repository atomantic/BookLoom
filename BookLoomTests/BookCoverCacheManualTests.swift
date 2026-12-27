import Foundation
import os
import SwiftData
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

    func test_data_coalescesConcurrentDownloadsWhenOneWaiterCancels() async {
        let url = URL(string: "https://m.media-amazon.com/shared-cover.jpg")!
        let bytes = Data([1, 2, 3])
        let responseGate = DispatchGroup()
        responseGate.enter()
        let requestStarted = XCTestExpectation(description: "download started")
        requestStarted.assertForOverFulfill = true
        CoverStubProtocol.reset([url.absoluteString: .held(bytes, responseGate, requestStarted)])
        let cache = cache!
        let session = URLSession.coverStub
        let first = Task { await cache.data(for: url, urlSession: session) }
        guard await XCTWaiter.fulfillment(of: [requestStarted], timeout: 5) == .completed else {
            responseGate.leave()
            first.cancel()
            return XCTFail("Download never started")
        }

        let second = Task { await cache.data(for: url, urlSession: session) }
        // Give the second caller time to join while the stub keeps the first request open.
        try? await Task.sleep(for: .milliseconds(150))
        first.cancel()
        responseGate.leave()

        let result = await second.value
        _ = await first.value
        XCTAssertEqual(result, bytes)
        XCTAssertEqual(CoverStubProtocol.requestedURLs, [url.absoluteString])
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

    func test_data_cancelsUnfinishedStreamWhenCallerIsCancelled() async {
        let url = URL(string: "https://m.media-amazon.com/unfinished.jpg")!
        let started = expectation(description: "Stream delivered its first chunk")
        let stopped = expectation(description: "URLSession cancelled the stream")
        let completed = expectation(description: "The caller resumed")
        CoverStubProtocol.reset([
            url.absoluteString: .unfinished(
                Data(repeating: 1, count: 1024),
                contentLength: nil,
                started: started,
                stopped: stopped
            )
        ])

        let task = Task { [cache = cache!] in
            let result = await cache.data(for: url, urlSession: .coverStub)
            XCTAssertNil(result)
            completed.fulfill()
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        await fulfillment(of: [stopped, completed], timeout: 5)

        let cached = await cache.cachedData(for: url)
        XCTAssertNil(cached)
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

        cache.removeManual(identifier: "submission-4")

        let retrieved = await cache.cachedData(for: url!)
        XCTAssertNil(retrieved)
    }

    func test_removeManual_evictsEveryVersionAndSizeForOnlyThatIdentifier() async throws {
        let bytes = try makeTestCoverPNG(pixelSize: 64)
        let first = await cache.storeManual(data: bytes, identifier: "manual cover")
        let second = await cache.storeManual(data: bytes, identifier: "manual cover")
        let other = await cache.storeManual(data: bytes, identifier: "other")
        let removedURLs = try [XCTUnwrap(first), XCTUnwrap(second)]
        let keptURL = try XCTUnwrap(other)
        for url in removedURLs + [keptURL] {
            for size in [32, 64] as [CGFloat] {
                let image = await cache.thumbnail(for: url, maxPixelSize: size)
                XCTAssertNotNil(image)
                XCTAssertTrue(cache.cachedThumbnail(for: url, maxPixelSize: size) === image)
            }
        }

        cache.removeManual(identifier: "manual cover")

        for url in removedURLs {
            XCTAssertNil(cache.cachedThumbnail(for: url, maxPixelSize: 32))
            XCTAssertNil(cache.cachedThumbnail(for: url, maxPixelSize: 64))
        }
        XCTAssertNotNil(cache.cachedThumbnail(for: keptURL, maxPixelSize: 32))
    }

    func test_purgeAll_evictsManualAndRemoteThumbnails() async throws {
        let bytes = try makeTestCoverPNG(pixelSize: 64)
        let stored = await cache.storeManual(data: bytes, identifier: "reset")
        let manualURL = try XCTUnwrap(stored)
        let remoteURL = URL(string: "https://m.media-amazon.com/reset-cover.jpg")!
        CoverStubProtocol.reset([remoteURL.absoluteString: .body(bytes)])
        let remoteData = await cache.data(for: remoteURL, urlSession: .coverStub)
        XCTAssertEqual(remoteData, bytes)
        for url in [manualURL, remoteURL] {
            let image = await cache.thumbnail(for: url, maxPixelSize: 32)
            XCTAssertNotNil(image)
            XCTAssertNotNil(cache.cachedThumbnail(for: url, maxPixelSize: 32))
        }

        try await cache.purgeAll()

        XCTAssertNil(cache.cachedThumbnail(for: manualURL, maxPixelSize: 32))
        XCTAssertNil(cache.cachedThumbnail(for: remoteURL, maxPixelSize: 32))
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

    func test_purgeAll_clearsManualAndRemoteRoots() async throws {
        let manualURL = await cache.storeManual(data: Data(repeating: 1, count: 64), identifier: "submission-6")
        XCTAssertNotNil(manualURL)

        try await cache.purgeAll()

        let result = await cache.cachedData(for: manualURL!)
        XCTAssertNil(result)
    }

    func test_purgeAllPropagatesFirstFailureAfterAttemptingEveryRoot() async throws {
        let remoteRoot = tempRoot.appendingPathComponent("BookCoverCache", isDirectory: true)
        let manager = FailingRemovalFileManager(failingPath: remoteRoot.path)
        let manual = tempManualRoot!
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: manual, withIntermediateDirectories: true)
        let failingCache = BookCoverCache(rootURL: tempRoot, manualRootURL: manual, fileManager: manager)

        do {
            try await failingCache.purgeAll()
            XCTFail("Expected the remote root removal failure")
        } catch {
            XCTAssertEqual((error as NSError).code, CocoaError.fileWriteUnknown.rawValue)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: manual.path), "The second root must still be attempted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: remoteRoot.path))
    }

    // MARK: - Orphan cleanup

    func test_manualCoverIdentifier_matchesStoredFileAndRejectsOtherURLs() async {
        let url = await cache.storeManual(data: Data([1]), identifier: "../odd id é")
        let identifier = BookCoverCache.manualCoverIdentifier(from: url!.absoluteString)
        XCTAssertNotNil(identifier)

        cache.removeManual(identifier: identifier!)
        let retrieved = await cache.cachedData(for: url!)
        XCTAssertNil(retrieved)

        XCTAssertNil(BookCoverCache.manualCoverIdentifier(from: ""))
        XCTAssertNil(BookCoverCache.manualCoverIdentifier(from: "bookloom://manual-cover"))
        XCTAssertNil(BookCoverCache.manualCoverIdentifier(from: "https://covers.openlibrary.org/b/id/1-L.jpg"))
    }

    @MainActor
    func test_prune_keepsCoverWhileAnyRecordOrPendingImportReferencesIt() async throws {
        let context = try makeContext()
        let defaults = makeDefaults()
        let stored = await cache.storeManual(data: Data([1]), identifier: "shared")!
        let cover = stored.absoluteString
        // A later upload's cache-busting query must not hide the shared file.
        let olderCover = BookCoverCache.manualCoverURL(identifier: "shared", version: 1).absoluteString
        let book = LibraryBook(title: "Piranesi", coverURL: cover)
        let submission = BookSubmission(title: "Piranesi", coverURL: olderCover)
        context.insert(book)
        context.insert(submission)
        let importURL = URL(string: "https://www.goodreads.com/book/show/1")!
        SharedImportInbox.enqueue(importURL, defaults: defaults)
        SharedImportInbox.update(importURL, defaults: defaults) { $0.coverURLString = cover }
        try context.save()

        func prune() async -> Data? {
            BookCoverCache.pruneUnreferencedManualCovers(
                previously: [cover], in: context, cache: cache, importDefaults: defaults
            )
            return await cache.cachedData(for: stored)
        }

        context.delete(book)
        try context.save()
        var remaining = await prune()
        XCTAssertNotNil(remaining, "The club proposal still uses the cover")

        context.delete(submission)
        try context.save()
        remaining = await prune()
        XCTAssertNotNil(remaining, "The pending import still uses the cover")

        SharedImportInbox.remove(importURL, defaults: defaults)
        remaining = await prune()
        XCTAssertNil(remaining)
    }

    @MainActor
    func test_prune_keepsCoverAnUnsavedEditWouldRollBackTo() async throws {
        let context = try makeContext()
        let stored = await cache.storeManual(data: Data([1]), identifier: "edited")!
        let book = LibraryBook(title: "Piranesi", coverURL: stored.absoluteString)
        context.insert(book)
        try context.save()

        book.coverURL = ""
        BookCoverCache.pruneUnreferencedManualCovers(
            previously: [stored.absoluteString], in: context, cache: cache, importDefaults: makeDefaults()
        )

        let remaining = await cache.cachedData(for: stored)
        XCTAssertNotNil(remaining)
    }

    @MainActor
    func test_prune_keepsCoverWhileItsUploadIsInFlight() async throws {
        let context = try makeContext()
        let defaults = makeDefaults()
        BookCoverCache.beginUpload(identifier: "uploading")
        let stored = await cache.storeManual(data: Data([1]), identifier: "uploading")!

        BookCoverCache.pruneUnreferencedManualCovers(
            previously: [stored.absoluteString], in: context, cache: cache, importDefaults: defaults
        )
        var remaining = await cache.cachedData(for: stored)
        XCTAssertNotNil(remaining)

        BookCoverCache.endUpload(identifier: "uploading", in: context, cache: cache, importDefaults: defaults)
        remaining = await cache.cachedData(for: stored)
        XCTAssertNil(remaining, "Cleanup skipped during the upload runs when it ends")
    }

    @MainActor
    func test_endUpload_keepsCoverNowOnARecord() async throws {
        let context = try makeContext()
        BookCoverCache.beginUpload(identifier: "uploaded")
        let stored = await cache.storeManual(data: Data([1]), identifier: "uploaded")!
        context.insert(LibraryBook(title: "Piranesi", coverURL: stored.absoluteString))

        BookCoverCache.endUpload(identifier: "uploaded", in: context, cache: cache, importDefaults: makeDefaults())
        let remaining = await cache.cachedData(for: stored)
        XCTAssertNotNil(remaining)
    }

    @MainActor
    func test_deletingShelfBookAndClub_removesSharedCoverOnlyAfterBothAreGone() async throws {
        let context = try makeContext()
        let (url, cover) = try await storeSharedCover()
        let book = LibraryBook(title: "Piranesi", coverURL: cover)
        let club = BookClub(name: "Sunday Pages")
        context.insert(book)
        context.insert(club)
        let submission = BookSubmission(title: "Piranesi", coverURL: cover)
        club.addSubmission(submission)
        context.insert(submission)
        try context.save()

        try LibraryMutationService.delete([book], context: context)
        var remaining = await BookCoverCache.shared.cachedData(for: url)
        XCTAssertNotNil(remaining)

        try await ClubAdminService.deleteClub(
            club,
            context: context,
            localMemberID: "me",
            activeClubStore: ActiveClubStore(),
            sideEffects: ClubAdminSideEffects(cleanupClub: { _, _ in }, revokeMember: { _, _ in })
        )
        remaining = await BookCoverCache.shared.cachedData(for: url)
        XCTAssertNil(remaining)
    }

    @MainActor
    func test_remoteSyncDeletion_removesCover() async throws {
        let context = try makeContext()
        let (url, cover) = try await storeSharedCover()
        let club = BookClub(name: "Sunday Pages")
        context.insert(club)
        let submission = BookSubmission(title: "Piranesi", coverURL: cover, submittedByMemberID: "them")
        club.addSubmission(submission)
        context.insert(submission)
        try context.save()

        try MemberShareSnapshotStore.merge(snapshots: [], into: club, context: context, localMemberID: "me")

        let remaining = await BookCoverCache.shared.cachedData(for: url)
        XCTAssertNil(remaining)
    }

    @MainActor
    func test_removingPendingImport_removesCoverOnlyItReferenced() async throws {
        let context = try makeContext()
        let defaults = makeDefaults()
        let (url, cover) = try await storeSharedCover()
        let importURL = URL(string: "https://www.goodreads.com/book/show/1")!
        SharedImportInbox.enqueue(importURL, defaults: defaults)
        let inbox = GoodreadsImportInbox(defaults: defaults)
        inbox.modelContext = context
        // Written behind the inbox's back, so its published list is stale.
        SharedImportInbox.update(importURL, defaults: defaults) { $0.coverURLString = cover }

        inbox.remove(importURL)

        let remaining = await BookCoverCache.shared.cachedData(for: url)
        XCTAssertNil(remaining)
    }

    /// Stores through the shared cache, which the deletion paths use.
    @MainActor
    private func storeSharedCover() async throws -> (URL, String) {
        let identifier = "test-\(UUID().uuidString)"
        let stored = await BookCoverCache.shared.storeManual(data: Data([1]), identifier: identifier)
        let url = try XCTUnwrap(stored)
        addTeardownBlock { BookCoverCache.shared.removeManual(identifier: identifier) }
        return (url, url.absoluteString)
    }

    @MainActor
    private func makeDefaults() -> UserDefaults {
        let suite = "BookCoverCacheTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    @MainActor
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        return ModelContext(container)
    }
}

private final class FailingRemovalFileManager: FileManager {
    private let failingPath: String

    init(failingPath: String) {
        self.failingPath = failingPath
        super.init()
    }

    override func removeItem(at URL: URL) throws {
        if URL.path == failingPath { throw CocoaError(.fileWriteUnknown) }
        try super.removeItem(at: URL)
    }
}

private final class CoverStubProtocol: URLProtocol, @unchecked Sendable {
    enum Stub {
        case body(Data)
        case held(Data, DispatchGroup, XCTestExpectation)
        case redirect(String)
        case unfinished(
            Data,
            contentLength: Int?,
            started: XCTestExpectation? = nil,
            stopped: XCTestExpectation? = nil
        )
    }

    private struct State {
        var stubs: [String: Stub] = [:]
        var requestedURLs: [String] = []
    }

    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    static var requestedURLs: [String] { state.withLock { $0.requestedURLs } }

    static func reset(_ stubs: [String: Stub]) {
        state.withLockUnchecked { $0 = State(stubs: stubs) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let stub = Self.state.withLockUnchecked({ state -> Stub? in
                  guard let stub = state.stubs[url.absoluteString] else { return nil }
                  state.requestedURLs.append(url.absoluteString)
                  return stub
              }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch stub {
        case .body(let data):
            respond(url: url, status: 200, headers: [:])
            sendBody(data)
            client?.urlProtocolDidFinishLoading(self)
        case .held(let data, let gate, let started):
            started.fulfill()
            gate.notify(queue: .global()) {
                self.respond(url: url, status: 200, headers: [:])
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        case .redirect(let target):
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
        case .unfinished(let data, let contentLength, let started, _):
            respond(url: url, status: 200, headers: contentLength.map { ["Content-Length": "\($0)"] } ?? [:])
            sendBody(data)
            started?.fulfill()
        }
    }

    private func sendBody(_ data: Data) {
        let chunkSize = 32 * 1024
        for offset in stride(from: data.startIndex, to: data.endIndex, by: chunkSize) {
            client?.urlProtocol(self, didLoad: data[offset..<min(offset + chunkSize, data.endIndex)])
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

    override func stopLoading() {
        guard let url = request.url,
              case .unfinished(_, _, _, let stopped) = Self.state.withLockUnchecked({ $0.stubs[url.absoluteString] }) else { return }
        stopped?.fulfill()
    }
}

private extension URLSession {
    static var coverStub: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverStubProtocol.self]
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }
}

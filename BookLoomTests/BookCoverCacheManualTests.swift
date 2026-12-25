import Foundation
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

import CoreGraphics
import CryptoKit
import Foundation
import os

private func sha256Hex(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

actor BookMetadataCache {
    static let shared = BookMetadataCache()

    private struct SearchPayload: Codable {
        let storedAt: Date
        let candidates: [BookMetadataCandidate]
    }

    private typealias GoodreadsResult = Result<BookMetadataCandidate, Error>

    private struct GoodreadsRequest {
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<GoodreadsResult, Never>]
    }

    private let fileManager: FileManager
    private let rootURL: URL
    private let timeToLive: TimeInterval
    private let expirationSweepInterval: TimeInterval = 60 * 60 * 24
    private var lastExpiredFileSweepAt: Date?
    private var goodreadsRequests: [String: GoodreadsRequest] = [:]
    private var goodreadsGeneration = 0

    init(
        rootURL: URL? = nil,
        timeToLive: TimeInterval = 60 * 60 * 24 * 30,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.timeToLive = timeToLive
        let baseURL = rootURL
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        self.rootURL = baseURL.appendingPathComponent("BookMetadataCache", isDirectory: true)
    }

    func cachedResults(title: String, author: String, now: Date = .now) -> [BookMetadataCandidate]? {
        cachedCandidates(at: searchURL(title: title, author: author), now: now)
    }

    func store(_ candidates: [BookMetadataCandidate], title: String, author: String, now: Date = .now) {
        storeCandidates(candidates, at: searchURL(title: title, author: author), now: now)
    }

    func cachedISBN(_ isbn: String, now: Date = .now) -> BookMetadataCandidate? {
        cachedCandidates(at: isbnURL(isbn), now: now)?.first
    }

    func store(_ candidate: BookMetadataCandidate, isbn: String, now: Date = .now) {
        storeCandidates([candidate], at: isbnURL(isbn), now: now)
    }

    func cachedGoodreads(bookID: String, now: Date = .now) -> BookMetadataCandidate? {
        cachedCandidates(at: goodreadsURL(bookID), now: now)?.first
    }

    func store(_ candidate: BookMetadataCandidate, goodreadsBookID: String, now: Date = .now) {
        storeCandidates([candidate], at: goodreadsURL(goodreadsBookID), now: now)
    }

    func loadGoodreads(
        bookID: String,
        fetch: @escaping @Sendable () async throws -> BookMetadataCandidate
    ) async throws -> BookMetadataCandidate {
        try Task.checkCancellation()
        if goodreadsRequests[bookID] == nil, let candidate = cachedGoodreads(bookID: bookID) {
            return candidate
        }

        let waiterID = UUID()
        let result: GoodreadsResult = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failure(CancellationError()))
                } else if goodreadsRequests[bookID] != nil {
                    goodreadsRequests[bookID]?.waiters[waiterID] = continuation
                } else {
                    // The cache owns the scrape. Individual callers can cancel
                    // their waits without interrupting the other callers.
                    let generation = goodreadsGeneration
                    let task = Task {
                        let result: GoodreadsResult
                        do {
                            result = .success(try await fetch())
                        } catch {
                            result = .failure(error)
                        }
                        finishGoodreads(bookID: bookID, generation: generation, result: result)
                    }
                    goodreadsRequests[bookID] = GoodreadsRequest(task: task, waiters: [waiterID: continuation])
                }
            }
        } onCancel: {
            Task { await self.cancelGoodreadsWaiter(bookID: bookID, waiterID: waiterID) }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func cancelGoodreadsWaiter(bookID: String, waiterID: UUID) {
        goodreadsRequests[bookID]?.waiters.removeValue(forKey: waiterID)?
            .resume(returning: .failure(CancellationError()))
    }

    private func finishGoodreads(bookID: String, generation: Int, result: GoodreadsResult) {
        guard goodreadsGeneration == generation,
              let request = goodreadsRequests.removeValue(forKey: bookID) else {
            return
        }
        if case .success(let candidate) = result {
            store(candidate, goodreadsBookID: bookID)
        }
        for waiter in request.waiters.values {
            waiter.resume(returning: result)
        }
    }

    // Exposes when callers have attached so the URL protocol tests can release
    // a response while the two imports are guaranteed to overlap.
    func goodreadsWaiterCount(bookID: String) -> Int {
        goodreadsRequests[bookID]?.waiters.count ?? 0
    }

    func purgeAll() throws {
        goodreadsGeneration += 1
        for request in goodreadsRequests.values {
            request.task.cancel()
            for waiter in request.waiters.values {
                waiter.resume(returning: .failure(CancellationError()))
            }
        }
        goodreadsRequests.removeAll()
        try removeIfPresent(rootURL)
    }

    private func cachedCandidates(at url: URL, now: Date) -> [BookMetadataCandidate]? {
        sweepExpiredFilesIfNeeded(now: now)
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(SearchPayload.self, from: data) else { return nil }
        guard !removeExpiredFile(at: url, payload: payload, now: now) else { return nil }
        return payload.candidates
    }

    private func storeCandidates(_ candidates: [BookMetadataCandidate], at url: URL, now: Date) {
        sweepExpiredFilesIfNeeded(now: now)
        let payload = SearchPayload(storedAt: now, candidates: candidates)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private func isExpired(_ payload: SearchPayload, now: Date) -> Bool {
        now.timeIntervalSince(payload.storedAt) > timeToLive
    }

    @discardableResult
    private func removeExpiredFile(at url: URL, payload: SearchPayload, now: Date) -> Bool {
        guard isExpired(payload, now: now) else { return false }
        try? fileManager.removeItem(at: url)
        return true
    }

    private func sweepExpiredFilesIfNeeded(now: Date) {
        if let lastExpiredFileSweepAt, now.timeIntervalSince(lastExpiredFileSweepAt) < expirationSweepInterval { return }
        let files: [URL]
        do {
            files = try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.fileNoSuchFile.rawValue {
                lastExpiredFileSweepAt = now
            }
            return
        }
        lastExpiredFileSweepAt = now
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let payload = try? JSONDecoder().decode(SearchPayload.self, from: data) else { continue }
            _ = removeExpiredFile(at: file, payload: payload, now: now)
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.fileNoSuchFile.rawValue else {
                throw error
            }
        }
    }

    private func searchURL(title: String, author: String) -> URL {
        cacheURL(for: ["search", normalized(title), normalized(author)])
    }

    private func isbnURL(_ isbn: String) -> URL {
        cacheURL(for: ["isbn", normalized(isbn)])
    }

    private func goodreadsURL(_ bookID: String) -> URL {
        cacheURL(for: ["goodreads", bookID])
    }

    private func cacheURL(for components: [String]) -> URL {
        let key = components.joined(separator: "|")
        return rootURL.appendingPathComponent("\(sha256Hex(key)).json", isDirectory: false)
    }

    private func normalized(_ value: String) -> String {
        value
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Streams and validates one cover response on the caller's session.
private final class CoverDownload: NSObject, URLSessionDataDelegate {
    private struct State {
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<Data?, Never>?
        var data: Data?
        var isCancelled = false
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(limit: Int) {
        self.limit = limit
    }

    func download(_ url: URL, urlSession: URLSession) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = urlSession.dataTask(with: url)
                task.delegate = self
                let shouldStart = state.withLock { state in
                    guard !state.isCancelled else { return false }
                    state.task = task
                    state.continuation = continuation
                    return true
                }
                if shouldStart {
                    task.resume()
                } else {
                    task.cancel()
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            let task = self.state.withLock { state in
                state.isCancelled = true
                state.data = nil
                return state.task
            }
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, BookCoverCache.isAllowedCoverRedirectURL(url) else {
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url,
              BookCoverCache.isAllowedCoverRedirectURL(finalURL),
              http.expectedContentLength <= limit else {
            state.withLock { $0.data = nil }
            completionHandler(.cancel)
            return
        }

        let accepted = state.withLock { state in
            guard !state.isCancelled else { return false }
            if state.data == nil {
                state.data = Data()
                if http.expectedContentLength > 0 {
                    state.data?.reserveCapacity(Int(http.expectedContentLength))
                }
            }
            return true
        }
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel = state.withLock { state in
            guard let byteCount = state.data?.count, data.count <= limit - byteCount else {
                state.data = nil
                return true
            }
            state.data?.append(data)
            return false
        }
        if shouldCancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The callback also runs after cancellation. Take the continuation and
        // release the task together so completion is delivered at most once.
        let (continuation, data) = state.withLock { state in
            let result = error == nil ? state.data : nil
            let continuation = state.continuation
            state.continuation = nil
            state.task = nil
            state.data = nil
            return (continuation, result)
        }
        continuation?.resume(returning: data)
    }
}

actor BookCoverCache {
    static let shared = BookCoverCache()

    /// URL scheme used for user-uploaded covers — the app's custom scheme. The
    /// bytes live in App Support (persistent, not iCloud-synced) and the
    /// synthetic URL string is what's stored in `coverURL` on `BookSubmission` /
    /// `LibraryBook` so the existing rendering path picks them up via the cache.
    static let manualCoverScheme = BookLoomURL.scheme
    static let manualCoverHost = "manual-cover"

    private let fileManager: FileManager
    private let rootURL: URL
    private let manualRootURL: URL
    private let imageDecoder = RemoteCoverImageDecoder()
    private struct Download {
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
    }
    private var inFlightDownloads: [URL: Download] = [:]
    /// Cover-image cap. Held below CloudKit's hard 1 MB (1024 * 1024)
    /// per-record limit with extra headroom for the snapshot fields a cover
    /// rides alongside, so a cached cover never blows the shared-snapshot record.
    private let maxCoverBytes = 700 * 1024

    /// Monotonic cache-busting token for manual cover URLs. Seeded from wall-clock
    /// ms (unique across launches) and strictly incremented per store so even
    /// back-to-back replacements within the same millisecond get distinct URLs.
    private var manualCoverVersion: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)

    init(rootURL: URL? = nil, manualRootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.rootURL = Self.defaultRootURL(rootURL: rootURL, fileManager: fileManager)
        self.manualRootURL = Self.defaultManualRootURL(rootURL: manualRootURL, fileManager: fileManager)
    }

    func cachedData(for url: URL) -> Data? {
        let fileURL = Self.isManualCoverURL(url)
            ? Self.manualFileURL(identifier: url.lastPathComponent, in: manualRootURL)
            : Self.cacheFileURL(for: url, in: rootURL)
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= maxCoverBytes else {
            return nil
        }
        return data
    }

    nonisolated func cachedThumbnail(for url: URL, maxPixelSize: CGFloat) -> CGImage? {
        imageDecoder.cachedImage(for: url, maxPixelSize: maxPixelSize)
    }

    func thumbnail(for url: URL, maxPixelSize: CGFloat) async -> CGImage? {
        if let image = cachedThumbnail(for: url, maxPixelSize: maxPixelSize) { return image }
        guard !Task.isCancelled else { return nil }
        let load = imageDecoder.beginLoad(for: url)
        defer { imageDecoder.endLoad(load) }
        guard let data = await data(for: url) else { return nil }
        return await imageDecoder.decode(data, for: url, maxPixelSize: maxPixelSize, load: load)
    }

    func data(for url: URL, urlSession: URLSession = .bookLoomEphemeral) async -> Data? {
        if let cached = cachedData(for: url) {
            return cached
        }

        // Cover URLs arrive from other club members and third-party pages, so
        // only allowlisted hosts are fetched. This also keeps manual covers off
        // the network: if their bytes aren't on disk (e.g. the user uploaded on
        // another device), render the placeholder.
        guard Self.isAllowedRemoteCoverURL(url) else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                if inFlightDownloads[url] != nil {
                    inFlightDownloads[url]?.waiters[id] = continuation
                    return
                }
                let task = Task {
                    let data = await Self.download(url, limit: maxCoverBytes, urlSession: urlSession)
                    // A cancelled task must never remove a replacement for the same URL.
                    guard !Task.isCancelled,
                          let download = inFlightDownloads.removeValue(forKey: url) else { return }
                    if let data {
                        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
                        try? data.write(to: Self.cacheFileURL(for: url, in: rootURL), options: [.atomic])
                    }
                    for waiter in download.waiters.values { waiter.resume(returning: data) }
                }
                inFlightDownloads[url] = Download(task: task, waiters: [id: continuation])
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, for: url) }
        }
    }

    private func cancelWaiter(_ id: UUID, for url: URL) {
        guard let waiter = inFlightDownloads[url]?.waiters.removeValue(forKey: id) else { return }
        if inFlightDownloads[url]?.waiters.isEmpty == true {
            inFlightDownloads.removeValue(forKey: url)?.task.cancel()
        }
        waiter.resume(returning: nil)
    }

    private nonisolated static func download(_ url: URL, limit: Int, urlSession: URLSession) async -> Data? {
        await CoverDownload(limit: limit).download(url, urlSession: urlSession)
    }

    /// Hosts a `coverURL` may name: the CDNs behind Open Library, Google Books
    /// and Goodreads covers.
    private static let coverHosts = [
        "covers.openlibrary.org",
        "books.google.com",
        "googleusercontent.com",
        "gr-assets.com",
        "images-na.ssl-images-amazon.com",
        "m.media-amazon.com",
        "goodreads.com"
    ]

    /// Open Library covers redirect to the Internet Archive. It serves arbitrary
    /// user uploads, so it is trusted only as a redirect target.
    private static let redirectOnlyCoverHosts = ["archive.org"]

    nonisolated static func isAllowedRemoteCoverURL(_ url: URL) -> Bool {
        isSecureURL(url, onAnyOf: coverHosts)
    }

    nonisolated static func isAllowedCoverRedirectURL(_ url: URL) -> Bool {
        isSecureURL(url, onAnyOf: coverHosts + redirectOnlyCoverHosts)
    }

    /// The URL to render for a stored cover string: a manual upload or an
    /// allowed remote cover, otherwise nil.
    nonisolated static func displayableCoverURL(from value: String) -> URL? {
        guard let url = URL(string: value.trimmed),
              isManualCoverURL(url) || isAllowedRemoteCoverURL(url) else {
            return nil
        }
        return url
    }

    /// HTTPS, no userinfo, and a host equal to or a subdomain of one of
    /// `domains`. IP literals, `localhost` and `.local` names never match.
    private nonisolated static func isSecureURL(_ url: URL, onAnyOf domains: [String]) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              // Refuse escapes and other oddities that could be re-parsed as a different host.
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return false
        }
        return domains.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// Persist a user-uploaded cover under a stable identifier. Returns the
    /// synthetic URL to store on the model, or nil if the bytes exceed
    /// `maxCoverBytes` or disk write fails.
    ///
    /// The returned URL carries a `v` cache-busting query whose value changes on
    /// every store. The bytes always live at a path keyed only on the stable
    /// identifier (the `v` query is ignored by `cachedData`/`data`, which resolve
    /// via `lastPathComponent`), so a *replacement* upload overwrites the same
    /// file yet yields a different URL string — forcing `BookCoverTile`'s
    /// `.task(id: coverURL.absoluteString)` to reload instead of showing stale
    /// cached bytes.
    @discardableResult
    func storeManual(data: Data, identifier: String) -> URL? {
        guard data.count > 0, data.count <= maxCoverBytes else { return nil }
        let trimmedID = Self.sanitizedIdentifier(identifier)
        guard !trimmedID.isEmpty else { return nil }
        try? fileManager.createDirectory(at: manualRootURL, withIntermediateDirectories: true)
        let fileURL = Self.manualFileURL(identifier: trimmedID, in: manualRootURL)
        guard (try? data.write(to: fileURL, options: [.atomic])) != nil else { return nil }
        manualCoverVersion &+= 1
        return Self.manualCoverURL(identifier: trimmedID, version: manualCoverVersion)
    }

    /// Synchronous so cleanup can run in the same main-actor turn as its
    /// reference check.
    nonisolated func removeManual(identifier: String) {
        let trimmedID = Self.sanitizedIdentifier(identifier)
        guard !trimmedID.isEmpty else { return }
        try? FileManager.default.removeItem(at: Self.manualFileURL(identifier: trimmedID, in: manualRootURL))
        imageDecoder.removeManual(identifier: trimmedID)
    }

    func purgeAll() throws {
        for download in inFlightDownloads.values {
            download.task.cancel()
            for waiter in download.waiters.values { waiter.resume(returning: nil) }
        }
        inFlightDownloads.removeAll()
        imageDecoder.removeAll()
        var firstError: Error?
        for url in [rootURL, manualRootURL] {
            do {
                try removeIfPresent(url)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.fileNoSuchFile.rawValue else {
                throw error
            }
        }
    }

    /// Seed the on-disk cache synchronously. MUST be called before any
    /// `BookCoverCache.shared` access — there is no internal locking, so callers
    /// rely on a happens-before ordering with the first actor read.
    nonisolated static func seedSync(_ mappings: [(url: URL, data: Data)], fileManager: FileManager = .default) {
        let rootURL = defaultRootURL(rootURL: nil, fileManager: fileManager)
        let manualURL = defaultManualRootURL(rootURL: nil, fileManager: fileManager)
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: manualURL, withIntermediateDirectories: true)
        for (url, data) in mappings {
            let fileURL: URL = isManualCoverURL(url)
                ? manualFileURL(identifier: url.lastPathComponent, in: manualURL)
                : cacheFileURL(for: url, in: rootURL)
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    /// Build the synthetic URL for a manual cover. The optional `version` adds a
    /// cache-busting `v` query so a replaced upload yields a distinct URL string
    /// while still resolving to the same on-disk file via `lastPathComponent`.
    nonisolated static func manualCoverURL(identifier: String, version: UInt64? = nil) -> URL {
        let trimmed = sanitizedIdentifier(identifier)
        let query = version.map { "?v=\($0)" } ?? ""
        return URL(string: "\(manualCoverScheme)://\(manualCoverHost)/\(trimmed)\(query)")
            ?? URL(string: "\(manualCoverScheme)://\(manualCoverHost)/unknown")!
    }

    nonisolated static func isManualCoverURL(_ url: URL) -> Bool {
        url.scheme == manualCoverScheme && url.host == manualCoverHost
    }

    private static func defaultRootURL(rootURL: URL?, fileManager: FileManager) -> URL {
        let baseURL = rootURL
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return baseURL.appendingPathComponent("BookCoverCache", isDirectory: true)
    }

    /// Manual covers go in App Support so iOS doesn't purge them like cache.
    private static func defaultManualRootURL(rootURL: URL?, fileManager: FileManager) -> URL {
        if let rootURL { return rootURL }
        let appSupport = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("ManualBookCovers", isDirectory: true)
    }

    private static func cacheFileURL(for url: URL, in rootURL: URL) -> URL {
        rootURL.appendingPathComponent("\(sha256Hex(url.absoluteString)).data", isDirectory: false)
    }

    private static func manualFileURL(identifier: String, in rootURL: URL) -> URL {
        rootURL.appendingPathComponent("\(sanitizedIdentifier(identifier)).data", isDirectory: false)
    }

    /// Strip anything that isn't a safe filename character. Identifiers come
    /// from user-controlled IDs (selectionID / libraryID) so we don't trust
    /// them with raw path components.
    private static func sanitizedIdentifier(_ identifier: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return identifier.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : Character("_") }
            .map(String.init)
            .joined()
    }
}

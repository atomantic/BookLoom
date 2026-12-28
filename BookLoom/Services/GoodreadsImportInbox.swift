import Foundation
import Observation
import SwiftData
import os

/// Live, observable view of `SharedImportInbox` for SwiftUI. The underlying
/// queue lives in App Group `UserDefaults` so the iOS Share Extension can
/// enqueue items even while the host app is suspended; views subscribe
/// through this model so the queue is reflected in the UI without polling.
///
/// Two presentation paths feed `presentedItem`:
///   • `presentNextIfNeeded()` — used by auto-pop on app launch / foreground.
///     Only fires for items enqueued within the last `autoPresentMaxAge`
///     window so books the user has parked in Imports without saving don't
///     pop every time the app comes back. Records
///     URLs that were skipped (closed without saving) so the same book
///     doesn't pop again every time the app returns to active.
///   • `present(_:)` — used when the user explicitly taps a row in the
///     visible Imports list. Bypasses the skip set and the freshness window.
///
/// `prefetchAll()` resolves Goodreads metadata for unresolved entries in the
/// background so the banner can show real titles/covers without the user
/// opening every row.
@Observable
@MainActor
final class GoodreadsImportInbox {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "ImportInbox")
    /// How recently an entry must have been enqueued for the auto-pop path to
    /// surface it. Items older than this stay quietly in Imports — the user
    /// already chose not to save them during the first prompt.
    static let autoPresentMaxAge: TimeInterval = 60 * 10

    private(set) var pending: [SharedImportInbox.PendingImport] = []
    var presentedItem: SharedImportInbox.PendingImport?
    private var skippedThisSession: Set<URL> = []
    private var prefetching: Set<URL> = []
    private var failedThisSession: Set<URL> = []
    private var pendingPrefetchURLs: [URL] = []
    private var prefetchServicesByURL: [URL: BookMetadataService] = [:]
    private var prefetchTask: Task<Void, Never>?
    private var prefetchGeneration = 0
    private let defaults: UserDefaults?
    /// Lets removing an entry also remove a manual cover only it referenced.
    @ObservationIgnored var modelContext: ModelContext?

    init(defaults: UserDefaults? = SharedImportInbox.defaults) {
        self.defaults = defaults
        refresh()
    }

    func refresh() {
        let next = SharedImportInbox.peekAll(defaults: defaults)
        if next != pending {
            Self.logger.info("Imports refresh changed pending imports from \(self.pending.count, privacy: .public) to \(next.count, privacy: .public)")
            pending = next
        } else {
            Self.logger.debug("Imports refresh saw \(next.count, privacy: .public) pending import(s)")
        }
    }

    func reset() {
        prefetchGeneration &+= 1
        prefetchTask?.cancel()
        prefetchTask = nil
        pending = []
        presentedItem = nil
        skippedThisSession.removeAll()
        prefetching.removeAll()
        failedThisSession.removeAll()
        pendingPrefetchURLs.removeAll()
        prefetchServicesByURL.removeAll()
    }

    func presentNextIfNeeded(now: Date = .now) {
        guard presentedItem == nil else { return }
        refresh()
        let cutoff = now.addingTimeInterval(-Self.autoPresentMaxAge)
        guard let next = pending.first(where: {
            $0.enqueuedAt >= cutoff && !skippedThisSession.contains($0.url)
        }) else { return }
        skippedThisSession.insert(next.url)
        presentedItem = next
    }

    struct StagedShelfImport: Sendable {
        let url: URL
        let title: String?
        let author: String?
        let coverURLString: String?
        let bookDescription: String?
        let publishedYear: Int?
        let isbn: String?
        let externalProvider: String?
        let externalID: String?
    }

    static func stageSubmissionForShelf(_ submission: BookSubmission) -> StagedShelfImport? {
        guard let url = goodreadsURL(for: submission) else { return nil }
        return StagedShelfImport(
            url: url,
            title: submission.title.isEmpty ? nil : submission.title,
            author: submission.author.isEmpty ? nil : submission.author,
            coverURLString: submission.coverURL.isEmpty ? nil : submission.coverURL,
            bookDescription: submission.bookDescription.isEmpty ? nil : submission.bookDescription,
            publishedYear: submission.publishedYear,
            isbn: submission.isbn.isEmpty ? nil : submission.isbn,
            externalProvider: submission.externalProvider.isEmpty ? nil : submission.externalProvider,
            externalID: submission.externalID.isEmpty ? nil : submission.externalID
        )
    }

    func commitStagedShelfImport(_ staged: StagedShelfImport, now: Date = .now) {
        let enqueueDate = now.addingTimeInterval(-Self.autoPresentMaxAge - 1)
        SharedImportInbox.enqueue(staged.url, defaults: defaults, now: enqueueDate)
        SharedImportInbox.update(staged.url, defaults: defaults) { entry in
            entry.title = staged.title
            entry.author = staged.author
            entry.coverURLString = staged.coverURLString
            entry.bookDescription = staged.bookDescription
            entry.publishedYear = staged.publishedYear
            entry.isbn = staged.isbn
            entry.externalProvider = staged.externalProvider
            entry.externalID = staged.externalID
            entry.metadataFetchedAt = now
        }
        skippedThisSession.insert(staged.url)
        refresh()
    }

    func isSkippedThisSession(_ url: URL) -> Bool {
        skippedThisSession.contains(url)
    }

    func existingPendingImport(for url: URL) -> SharedImportInbox.PendingImport? {
        SharedImportInbox.peekAll(defaults: defaults).first { $0.url == url }
    }

    func restorePendingImport(
        url: URL,
        previous: SharedImportInbox.PendingImport?,
        wasSkippedThisSession: Bool
    ) {
        if let previous {
            SharedImportInbox.enqueue(previous.url, defaults: defaults, now: previous.enqueuedAt)
            SharedImportInbox.update(previous.url, defaults: defaults) { entry in
                entry.title = previous.title
                entry.author = previous.author
                entry.coverURLString = previous.coverURLString
                entry.bookDescription = previous.bookDescription
                entry.publishedYear = previous.publishedYear
                entry.isbn = previous.isbn
                entry.externalProvider = previous.externalProvider
                entry.externalID = previous.externalID
                entry.metadataFetchedAt = previous.metadataFetchedAt
            }
        } else {
            SharedImportInbox.remove(url, defaults: defaults)
        }
        if wasSkippedThisSession {
            skippedThisSession.insert(url)
        } else {
            skippedThisSession.remove(url)
        }
        refresh()
    }

    static func canMoveToShelf(_ submission: BookSubmission) -> Bool {
        goodreadsURL(for: submission) != nil
    }

    /// GoodreadsLinkExtractor canonicalizes shared URLs to
    /// `https://www.goodreads.com/book/show/<id>`, so we can rebuild the same
    /// canonical URL from a Goodreads-sourced submission's externalID.
    private static func goodreadsURL(for submission: BookSubmission) -> URL? {
        guard submission.externalProvider == BookMetadataProvider.goodreads.rawValue,
              !submission.externalID.isEmpty,
              let url = URL(string: "https://www.goodreads.com/book/show/\(submission.externalID)") else {
            return nil
        }
        return url
    }

    func present(_ url: URL) {
        refresh()
        if let match = pending.first(where: { $0.url == url }) {
            presentedItem = match
        }
    }

    func dismiss(saved: Bool) {
        if saved, let url = presentedItem?.url {
            discard(url)
        }
        presentedItem = nil
        refresh()
    }

    func remove(_ url: URL) {
        discard(url)
        refresh()
    }

    private func discard(_ url: URL) {
        // Read the stored entry: `pending` may be behind shared storage.
        refresh()
        let coverURL = pending.first { $0.url == url }?.coverURLString
        SharedImportInbox.remove(url, defaults: defaults)
        forget(url)
        if let coverURL, let modelContext {
            BookCoverCache.pruneUnreferencedManualCovers(
                previously: [coverURL],
                in: modelContext,
                importDefaults: defaults
            )
        }
    }

    /// Whether a background fetch for this link is queued or running.
    func isFetching(_ url: URL) -> Bool {
        prefetching.contains(url)
    }

    /// Idempotent: callers can fire this on every foreground without worrying
    /// about duplicate work — entries already in flight are skipped. Network and
    /// server failures are retried by the next call; pages that can't be read
    /// are skipped until relaunch. Runs serially in a single Task
    /// to avoid both fan-out rate-limits and read-modify-write contention on
    /// the App-Group blob.
    func prefetchAll(metadataService: BookMetadataService = BookMetadataService()) {
        refresh()
        for item in pending where shouldPrefetch(item) {
            pendingPrefetchURLs.append(item.url)
            prefetchServicesByURL[item.url] = metadataService
            prefetching.insert(item.url)
        }
        guard prefetchTask == nil, !pendingPrefetchURLs.isEmpty else { return }
        let generation = prefetchGeneration
        prefetchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.prefetchGeneration == generation,
                      let work = self.takeNextPrefetch() else { break }
                await self.runPrefetch(work.url, service: work.service, generation: generation)
            }
            self?.finishPrefetchQueue(cancelled: Task.isCancelled, generation: generation)
        }
    }

    private struct PrefetchWork {
        let url: URL
        let service: BookMetadataService
    }

    private func takeNextPrefetch() -> PrefetchWork? {
        while !pendingPrefetchURLs.isEmpty {
            let url = pendingPrefetchURLs.removeFirst()
            guard let service = prefetchServicesByURL.removeValue(forKey: url) else {
                prefetching.remove(url)
                continue
            }
            return PrefetchWork(url: url, service: service)
        }
        return nil
    }

    private func finishPrefetchQueue(cancelled: Bool, generation: Int) {
        guard prefetchGeneration == generation else { return }
        if cancelled {
            for url in pendingPrefetchURLs {
                prefetching.remove(url)
                prefetchServicesByURL.removeValue(forKey: url)
            }
            pendingPrefetchURLs.removeAll()
        }
        prefetchTask = nil
    }

    private func shouldPrefetch(_ item: SharedImportInbox.PendingImport) -> Bool {
        if item.hasResolvedMetadata { return false }
        if prefetching.contains(item.url) { return false }
        if failedThisSession.contains(item.url) { return false }
        return true
    }

    private func runPrefetch(_ url: URL, service: BookMetadataService, generation: Int) async {
        defer {
            if prefetchGeneration == generation { prefetching.remove(url) }
        }
        do {
            let candidate = try await service.importFromGoodreads(url: url)
            guard !Task.isCancelled, prefetchGeneration == generation else { return }
            var resolved: SharedImportInbox.PendingImport?
            let written = SharedImportInbox.update(url, defaults: defaults) { entry in
                entry.apply(candidate)
                resolved = entry
            }
            if written, let resolved {
                Self.logger.info("📚 Prefetched \(url.absoluteString, privacy: .private): \(candidate.title, privacy: .private)")
                spliceInPlace(resolved)
            }
        } catch {
            if !Task.isCancelled, prefetchGeneration == generation, Self.isPermanentFailure(error) {
                failedThisSession.insert(url)
            }
            let nsError = error as NSError
            Self.logger.error("⚠️ Prefetch failed for \(url.absoluteString, privacy: .private) (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// True when asking again soon can't help. Anything else, such as being
    /// offline or a server error, is worth another try.
    private static func isPermanentFailure(_ error: Error) -> Bool {
        switch error as? BookMetadataError {
        case .goodreadsParseFailed, .invalidGoodreadsURL: true
        default: false
        }
    }

    /// Update the published `pending` array without re-reading the App Group
    /// blob. Avoids one full disk read + JSON decode per successful prefetch.
    private func spliceInPlace(_ updated: SharedImportInbox.PendingImport) {
        guard let index = pending.firstIndex(where: { $0.url == updated.url }) else { return }
        pending[index] = updated
    }

    private func forget(_ url: URL) {
        skippedThisSession.remove(url)
        prefetching.remove(url)
        pendingPrefetchURLs.removeAll { $0 == url }
        prefetchServicesByURL.removeValue(forKey: url)
        failedThisSession.remove(url)
    }
}

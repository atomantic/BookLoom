import Foundation
import SwiftData

extension BookCoverCache {
    /// Identifiers with an upload whose URL isn't on a record yet. Cleanup
    /// leaves their files alone.
    @MainActor private static var uploading: [String] = []

    /// Call before writing an upload, and `endUpload` once its URL is on a
    /// record or the upload is abandoned.
    @MainActor
    static func beginUpload(identifier: String) {
        uploading.append(manualCoverURL(identifier: identifier).lastPathComponent)
    }

    /// Rechecks the file too: its last reference may have gone while the upload
    /// was keeping cleanup away from it.
    @MainActor
    static func endUpload(
        identifier: String,
        in context: ModelContext,
        cache: BookCoverCache = .shared,
        importDefaults: UserDefaults? = SharedImportInbox.defaults
    ) {
        let coverURL = manualCoverURL(identifier: identifier)
        if let index = uploading.firstIndex(of: coverURL.lastPathComponent) {
            uploading.remove(at: index)
        }
        pruneUnreferencedManualCovers(
            previously: [coverURL.absoluteString],
            in: context,
            cache: cache,
            importDefaults: importDefaults
        )
    }

    /// The on-disk identifier behind a stored `coverURL` string, or nil when the
    /// string isn't a manual cover.
    nonisolated static func manualCoverIdentifier(from coverURLString: String) -> String? {
        guard let url = URL(string: coverURLString.trimmed),
              isManualCoverURL(url),
              !url.lastPathComponent.isEmpty,
              url.lastPathComponent != "/" else {
            return nil
        }
        return manualCoverURL(identifier: url.lastPathComponent).lastPathComponent
    }

    /// Delete the manual cover files behind `coverURLs` (the values records held
    /// before they were deleted or changed) that nothing references any more.
    /// Covers are shared by URL between Shelf books, club submissions and
    /// pending imports. Call only after the change has been saved. Both saved
    /// and unsaved references keep a file, as does a failed lookup.
    @MainActor
    static func pruneUnreferencedManualCovers(
        previously coverURLs: [String],
        in context: ModelContext,
        cache: BookCoverCache = .shared,
        importDefaults: UserDefaults? = SharedImportInbox.defaults
    ) {
        var orphans = Set(coverURLs.compactMap(manualCoverIdentifier(from:)))
        orphans.subtract(uploading)
        guard !orphans.isEmpty else { return }
        do {
            // The clean context still sees what a pending edit would roll back to.
            var references = SharedImportInbox.peekAll(defaults: importDefaults).compactMap(\.coverURLString)
            let manualCoverMarker = "\(manualCoverHost)/"
            for store in [context, ModelContext(context.container)] {
                references += try store.fetch(FetchDescriptor<LibraryBook>(
                    predicate: #Predicate { $0.coverURL.localizedStandardContains(manualCoverMarker) }
                )).map(\.coverURL)
                references += try store.fetch(FetchDescriptor<BookSubmission>(
                    predicate: #Predicate { $0.coverURL.localizedStandardContains(manualCoverMarker) }
                )).map(\.coverURL)
            }
            orphans.subtract(references.compactMap(manualCoverIdentifier(from:)))
        } catch {
            return
        }
        orphans.forEach(cache.removeManual(identifier:))
    }
}

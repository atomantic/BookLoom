import Foundation
import SwiftData

extension BookCoverCache {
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
        guard !orphans.isEmpty else { return }
        do {
            // The clean context still sees what a pending edit would roll back to.
            var references = SharedImportInbox.peekAll(defaults: importDefaults).compactMap(\.coverURLString)
            for store in [context, ModelContext(context.container)] {
                references += try store.fetch(FetchDescriptor<LibraryBook>()).map(\.coverURL)
                references += try store.fetch(FetchDescriptor<BookSubmission>()).map(\.coverURL)
            }
            orphans.subtract(references.compactMap(manualCoverIdentifier(from:)))
        } catch {
            return
        }
        orphans.forEach(cache.removeManual(identifier:))
    }
}

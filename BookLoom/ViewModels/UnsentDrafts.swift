import SwiftData
import SwiftUI

/// Notes and discussion questions that have been typed but not saved. The iPad
/// and Mac sidebars destroy a section's screens when another is chosen, so this
/// text lives above them. Keyed by book, so it can't reach another book or club.
/// Held in memory only.
@Observable @MainActor
final class UnsentDrafts {
    private enum Kind { case note, question }

    private struct Key: Hashable {
        let kind: Kind
        let book: PersistentIdentifier
    }

    private var texts: [Key: String] = [:]

    func note(for submission: BookSubmission) -> Binding<String> {
        text(Key(kind: .note, book: submission.persistentModelID))
    }

    func question(for submission: BookSubmission) -> Binding<String> {
        text(Key(kind: .question, book: submission.persistentModelID))
    }

    private func text(_ key: Key) -> Binding<String> {
        Binding(
            get: { self.texts[key] ?? "" },
            set: { self.texts[key] = $0.isEmpty ? nil : $0 }
        )
    }
}

import SwiftData

extension PersistentModel {
    /// SwiftData clears isDeleted and detaches a deleted row after saving.
    var isAttachedToContext: Bool {
        !isDeleted && modelContext != nil
    }

    @MainActor
    func requireAttachment(onRemoval: () -> Void) -> Bool {
        guard isAttachedToContext else {
            onRemoval()
            return false
        }
        return true
    }
}

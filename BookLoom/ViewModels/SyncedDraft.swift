/// An editable copy of a stored value that sync can change underneath the editor.
/// An untouched draft follows the stored value; an edited one is left alone.
struct SyncedDraft<Value: Equatable> {
    var value: Value
    private var baseline: Value

    init(_ value: Value) {
        self.value = value
        baseline = value
    }

    /// Call on first display and whenever the stored value changes.
    mutating func load(_ stored: Value) {
        if value == baseline {
            value = stored
        }
        baseline = stored
    }

    /// Call after the user's own save, which may have normalized the draft.
    mutating func reset(_ stored: Value) {
        value = stored
        baseline = stored
    }
}

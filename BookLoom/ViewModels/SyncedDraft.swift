/// An editable copy of a stored value that sync can change underneath the editor.
/// An untouched draft follows the stored value. Load records field by field
/// when their fields can be edited independently.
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

    /// Load a record whose fields can be edited and synced independently.
    mutating func load<Field: Equatable>(
        _ stored: Value,
        preservingEditsIn fields: [WritableKeyPath<Value, Field>]
    ) {
        var updated = stored
        for field in fields where value[keyPath: field] != baseline[keyPath: field] {
            updated[keyPath: field] = value[keyPath: field]
        }
        value = updated
        baseline = stored
    }

    /// Call after the user's own save, which may have normalized the draft.
    mutating func reset(_ stored: Value) {
        value = stored
        baseline = stored
    }
}

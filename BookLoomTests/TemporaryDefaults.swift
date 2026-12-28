import Foundation

/// Helpers for `UserDefaults` suites used by tests.
///
/// The unsigned macOS test host runs outside the sandbox, so a plain
/// `UserDefaults(suiteName: uuid)` writes a plist into `~/Library/Preferences`,
/// and `removePersistentDomain` only empties that file. A suite named by an
/// absolute path keeps its plist inside a per-suite folder, which `remove`
/// deletes along with the values.
enum TemporaryDefaults {
    /// A suite name that is an absolute path inside a new, unique temporary folder.
    static func suiteName(_ label: String) -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(label).path
    }

    /// Clears the suite's values and deletes the temporary folder created for it.
    static func remove(_ suiteName: String) {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: suiteName).deletingLastPathComponent())
    }
}

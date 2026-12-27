import Foundation
import Observation

@MainActor
@Observable
final class DataResetNotice {
    private(set) var title = ""
    private(set) var message: String?

    var isPresented: Bool {
        message != nil
    }

    func present(error: Error) {
        switch error {
        case DataResetError.cloudKitDeferred(let underlying, let localCleanupError):
            if let localCleanupError {
                title = "Cleanup incomplete"
                message = "Your clubs, Shelf, and settings were deleted, but some local cache files could not be removed. iCloud cleanup will retry the next time you open BookLoom with an internet connection.\n\n\(localCleanupError.localizedDescription)\n\(underlying.localizedDescription)"
            } else {
                title = "Local data deleted"
                message = "Local data was deleted; iCloud cleanup will retry the next time you open BookLoom with an internet connection.\n\n\(underlying.localizedDescription)"
            }
        case DataResetError.localCleanupIncomplete(let underlying):
            title = "Local cleanup incomplete"
            message = "Your clubs, Shelf, and settings were deleted, but some local cache files could not be removed.\n\n\(underlying.localizedDescription)"
        default:
            title = "Couldn't delete all data"
            message = "BookLoom couldn't finish deleting your saved data. Nothing else will be cleared until the local database can be saved. Try again, then restart the app if the problem continues.\n\n\(error.localizedDescription)"
        }
    }

    func dismiss() {
        message = nil
    }
}

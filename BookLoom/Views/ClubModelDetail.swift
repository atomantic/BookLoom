import SwiftData
import SwiftUI

/// Avoids reading model properties while a removed record's screen is dismissed.
struct ClubModelDetail<Model: PersistentModel, Detail: View>: View {
    @Environment(\.modelContext) private var context
    @State private var observedRemoval = false

    let model: Model
    let isRemoved: Bool
    @ViewBuilder let detail: () -> Detail

    init(_ model: Model, isRemoved: Bool = false, @ViewBuilder detail: @escaping () -> Detail) {
        self.model = model
        self.isRemoved = isRemoved
        self.detail = detail
    }

    var body: some View {
        Group {
            if isRemoved || observedRemoval || !model.isAttachedToContext {
                RemovedClubModelScreen()
            } else {
                detail()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave, object: context)) { _ in
            // Attachment is SwiftData metadata and does not invalidate the view on its own.
            if !model.isAttachedToContext {
                observedRemoval = true
            }
        }
    }
}

struct RemovedClubModelScreen: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear.bookLoomScreenBackground()
            .task { dismiss() }
    }
}

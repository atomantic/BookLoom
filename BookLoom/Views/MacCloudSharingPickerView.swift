#if os(macOS)
import AppKit
import CloudKit
import SwiftUI
import os

/// macOS counterpart to UICloudSharingController. Registering the CKShare on
/// an item provider gives the system share sheet ownership of recipient lookup
/// and participant creation without exposing a reusable public URL.
struct MacCloudSharingPickerView: NSViewRepresentable {
    let clubName: String
    let share: CKShare
    let container: CKContainer
    let onSaveFailure: @MainActor (Error) -> Void
    let onShareSaved: @MainActor (CKShare) -> Void
    let onSharingStopped: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSaveFailure: onSaveFailure,
            onShareSaved: onShareSaved,
            onSharingStopped: onSharingStopped
        )
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            title: "Invite Members Privately",
            target: context.coordinator,
            action: #selector(Coordinator.showSharingPicker(_:))
        )
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.image = NSImage(systemSymbolName: "person.2.badge.plus", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        context.coordinator.item = (share, container)
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.item = (share, container)
        context.coordinator.onSaveFailure = onSaveFailure
        context.coordinator.onShareSaved = onShareSaved
        context.coordinator.onSharingStopped = onSharingStopped
    }

    @MainActor
    final class Coordinator: NSObject, NSSharingServicePickerDelegate, NSCloudSharingServiceDelegate {
        private let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "CloudSharing")
        /// Set by the view rather than at init so tests can drive the delegate
        /// methods without a CKContainer, which traps without the iCloud entitlement.
        var item: (share: CKShare, container: CKContainer)?
        var onSaveFailure: @MainActor (Error) -> Void
        var onShareSaved: @MainActor (CKShare) -> Void
        var onSharingStopped: @MainActor () -> Void
        private var picker: NSSharingServicePicker?
        /// AppKit holds its delegates weakly, and a save or stop can finish
        /// after the invite sheet is gone. Stop and failure release the entry;
        /// a dismissal that sends neither keeps its small coordinator around.
        private static var inFlight: Set<Coordinator> = []

        init(
            onSaveFailure: @escaping @MainActor (Error) -> Void,
            onShareSaved: @escaping @MainActor (CKShare) -> Void,
            onSharingStopped: @escaping @MainActor () -> Void
        ) {
            self.onSaveFailure = onSaveFailure
            self.onShareSaved = onShareSaved
            self.onSharingStopped = onSharingStopped
        }

        @objc func showSharingPicker(_ sender: NSButton) {
            guard let item else { return }
            let options = CKAllowedSharingOptions(
                allowedParticipantPermissionOptions: .readWrite,
                allowedParticipantAccessOptions: .specifiedRecipientsOnly
            )
            let itemProvider = NSItemProvider()
            itemProvider.registerCKShare(
                item.share,
                container: item.container,
                allowedSharingOptions: options
            )
            let picker = NSSharingServicePicker(items: [itemProvider])
            picker.delegate = self
            self.picker = picker
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }

        nonisolated func sharingServicePicker(
            _ sharingServicePicker: NSSharingServicePicker,
            delegateFor sharingService: NSSharingService
        ) -> (any NSSharingServiceDelegate)? {
            onMainActor { Self.inFlight.insert($0) }
            return self
        }

        // `sharingService(_:didCompleteForItems:error:)` is deliberately absent:
        // implementing it stops AppKit from sending this failure callback.
        nonisolated func sharingService(
            _ sharingService: NSSharingService,
            didFailToShareItems items: [Any],
            error: any Error
        ) {
            onMainActor { coordinator in
                Self.inFlight.remove(coordinator)
                let nsError = error as NSError
                guard !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) else { return }
                coordinator.logger.error("CKShare save failed: \(error.localizedDescription, privacy: .private)")
                coordinator.onSaveFailure(error)
            }
        }

        nonisolated func sharingService(_ sharingService: NSSharingService, didSave share: CKShare) {
            onMainActor { $0.onShareSaved(share) }
        }

        nonisolated func sharingService(_ sharingService: NSSharingService, didStopSharing share: CKShare) {
            onMainActor { coordinator in
                Self.inFlight.remove(coordinator)
                coordinator.onSharingStopped()
            }
        }

        /// AppKit does not document which thread the CloudKit callbacks use.
        private nonisolated func onMainActor(_ work: @escaping @MainActor @Sendable (Coordinator) -> Void) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { work(self) }
            } else {
                Task { @MainActor in work(self) }
            }
        }
    }
}
#endif

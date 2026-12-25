#if os(macOS)
import AppKit
import CloudKit
import XCTest
@testable import BookLoom

@MainActor
final class MacCloudSharingPickerTests: XCTestCase {
    private var failures: [NSError] = []
    private var savedShares: [CKShare] = []
    private var stopCount = 0

    private let share = CKShare(recordZoneID: CKRecordZone.ID(zoneName: "club"))
    private let service = NSSharingService(title: "Test", image: NSImage(), alternateImage: nil) {}

    /// AppKit looks these up by Objective-C selector; a near-miss Swift
    /// signature still compiles but is never called.
    func testCoordinatorRespondsToAppKitSelectors() {
        let coordinator = makeCoordinator()

        for selector in [
            "sharingServicePicker:delegateForSharingService:",
            "sharingService:didFailToShareItems:error:",
            "sharingService:didSaveShare:",
            "sharingService:didStopSharing:",
        ] {
            XCTAssertTrue(coordinator.responds(to: NSSelectorFromString(selector)), selector)
        }
        XCTAssertFalse(coordinator.responds(to: NSSelectorFromString("sharingService:didCompleteForItems:error:")))
    }

    func testPickerHandsServicesTheCoordinatorAsDelegate() {
        let coordinator = makeCoordinator()

        let delegate = coordinator.sharingServicePicker(NSSharingServicePicker(items: []), delegateFor: service)

        XCTAssertTrue(delegate === coordinator)
    }

    func testEveryOperationKeepsItsCoordinatorAfterTheViewIsGone() {
        weak var first: MacCloudSharingPickerView.Coordinator?
        weak var second: MacCloudSharingPickerView.Coordinator?
        autoreleasepool {
            first = chooseService()
            second = chooseService()
        }

        first?.sharingService(service, didStopSharing: share)
        second?.sharingService(service, didStopSharing: share)

        XCTAssertEqual(stopCount, 2)
    }

    private func chooseService() -> MacCloudSharingPickerView.Coordinator {
        let coordinator = makeCoordinator()
        _ = coordinator.sharingServicePicker(NSSharingServicePicker(items: []), delegateFor: service)
        return coordinator
    }

    func testSaveAndStopCallbacksAreForwarded() {
        let coordinator = makeCoordinator()

        coordinator.sharingService(service, didSave: share)
        coordinator.sharingService(service, didStopSharing: share)

        XCTAssertEqual(savedShares, [share])
        XCTAssertEqual(stopCount, 1)
        XCTAssertTrue(failures.isEmpty)
    }

    func testFailureIsForwardedButUserCancellationIsNot() {
        let coordinator = makeCoordinator()
        let failure = NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)

        coordinator.sharingService(service, didFailToShareItems: [], error: CocoaError(.userCancelled))
        coordinator.sharingService(service, didFailToShareItems: [], error: failure)

        XCTAssertEqual(failures, [failure])
    }

    private func makeCoordinator() -> MacCloudSharingPickerView.Coordinator {
        MacCloudSharingPickerView.Coordinator(
            onSaveFailure: { self.failures.append($0 as NSError) },
            onShareSaved: { self.savedShares.append($0) },
            onSharingStopped: { self.stopCount += 1 }
        )
    }
}
#endif

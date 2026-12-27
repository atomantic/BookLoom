import CloudKit
import XCTest
@testable import BookLoom

final class InviteLoadErrorTests: XCTestCase {
    func test_mapsCloudKitAuthErrorsToActionableStates() {
        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: CKErrorDomain, code: CKError.notAuthenticated.rawValue)),
            .notSignedIntoICloud
        )

        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: CKErrorDomain, code: CKError.accountTemporarilyUnavailable.rawValue)),
            .iCloudDriveOff
        )
    }

    func test_mapsCloudKitNetworkErrors() {
        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)),
            .networkUnavailable
        )
    }

    func test_mapsNestedPartialCloudKitAuthAndNetworkErrors() {
        let recordID = CKRecord.ID(recordName: "Invite-Test")
        let cases: [(CKError.Code, InviteLoadError)] = [
            (.notAuthenticated, .notSignedIntoICloud),
            (.accountTemporarilyUnavailable, .iCloudDriveOff),
            (.networkUnavailable, .networkUnavailable),
            (.networkFailure, .networkUnavailable)
        ]

        for (code, expected) in cases {
            let nested = NSError(domain: CKErrorDomain, code: code.rawValue)
            let error = NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [recordID: nested]
            ])
            XCTAssertEqual(InviteLoadError.from(error), expected, "Unexpected mapping for \(code)")
        }
    }

    func test_mapsUrlNetworkErrorsAndPreservesSharingErrorDescriptions() {
        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)),
            .networkUnavailable
        )
        XCTAssertEqual(
            InviteLoadError.from(SharingError.snapshotTooLarge),
            .other("The shared club is too large to publish right now.")
        )
        XCTAssertEqual(
            InviteLoadError.from(SharingError.missingLocalMemberID),
            .other("Set your member name in Settings before sharing changes.")
        )
        let cancelledRequest = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertEqual(InviteLoadError.from(cancelledRequest), .other(CloudKitErrorDescriber.describe(cancelledRequest)))
    }

    func testAuthErrorsTakePrecedenceInMixedPartialFailure() {
        let firstID = CKRecord.ID(recordName: "Invite-Test-1")
        let secondID = CKRecord.ID(recordName: "Invite-Test-2")
        let authError = NSError(domain: CKErrorDomain, code: CKError.notAuthenticated.rawValue)
        let networkError = NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)
        let errors = [
            NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [firstID: authError, secondID: networkError]
            ]),
            NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [firstID: networkError, secondID: authError]
            ])
        ]

        for error in errors {
            XCTAssertEqual(InviteLoadError.from(error), .notSignedIntoICloud)
        }
    }

    func test_usesMessageFallbacksForWrappedAuthErrors() {
        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: "Wrapped", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Account temporarily unavailable due to bad or missing auth token"
            ])),
            .iCloudDriveOff
        )

        XCTAssertEqual(
            InviteLoadError.from(NSError(domain: "Wrapped", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "User is not signed in"
            ])),
            .notSignedIntoICloud
        )
    }

    func test_actionHintsPointToCurrentAppleAccountSettings() {
        #if os(macOS)
        XCTAssertEqual(
            InviteLoadError.notSignedIntoICloud.actionHint,
            "Open System Settings and sign in with your Apple Account, then come back."
        )
        XCTAssertEqual(
            InviteLoadError.iCloudDriveOff.actionHint,
            "Open System Settings → Apple Account → iCloud, turn on iCloud Drive, then come back."
        )
        #else
        XCTAssertEqual(
            InviteLoadError.notSignedIntoICloud.actionHint,
            "Open Settings and sign in with your Apple Account, then come back."
        )
        XCTAssertEqual(
            InviteLoadError.iCloudDriveOff.actionHint,
            "Open Settings → Apple Account → iCloud, turn on iCloud Drive, then come back."
        )
        #endif
    }

    func test_mapsProductionShareSchemaFailureToSetupState() {
        let recordID = CKRecord.ID(recordName: "Share-Test")
        let partialError = NSError(domain: CKErrorDomain, code: CKError.serverRejectedRequest.rawValue, userInfo: [
            NSLocalizedDescriptionKey: "Cannot create new type cloudkit.share in production schema"
        ])
        let error = NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
            NSLocalizedDescriptionKey: "Error saving record",
            CKPartialErrorsByItemIDKey: [recordID: partialError]
        ])

        XCTAssertEqual(
            InviteLoadError.from(error),
            .productionSchemaMissing
        )
    }

    func test_otherErrorsExposeDiagnosticDomainCodeAndMessage() {
        let error = NSError(domain: "ExampleDomain", code: 42, userInfo: [
            NSLocalizedDescriptionKey: "Specific failure"
        ])

        XCTAssertEqual(
            InviteLoadError.from(error),
            .other("ExampleDomain#42: Specific failure")
        )
    }
}

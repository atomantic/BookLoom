import CloudKit
import XCTest
@testable import BookLoom

final class ShareSaveResultResolverTests: XCTestCase {
    func test_returnsSavedShareWhenCloudKitIncludesItInResults() throws {
        let root = CKRecord(recordType: "BookClubShareRoot")
        let share = CKShare(rootRecord: root)

        let resolution = try ShareSaveResultResolver.resolve(
            saveResults: [share.recordID: .success(share)],
            fallback: CKShare(rootRecord: root)
        )

        XCTAssertTrue(resolution.share === share)
        XCTAssertFalse(resolution.needsHydration)
    }

    func test_fallsBackToCreatedShareWhenModifyRecordsSucceededWithoutShareResult() throws {
        let root = CKRecord(recordType: "BookClubShareRoot")
        let fallback = CKShare(rootRecord: root)

        let resolution = try ShareSaveResultResolver.resolve(
            saveResults: [root.recordID: .success(root)],
            fallback: fallback
        )

        XCTAssertTrue(resolution.share === fallback)
        XCTAssertTrue(resolution.needsHydration)
    }

    func test_throwsPerRecordFailureWhenCloudKitReportsOne() {
        let root = CKRecord(recordType: "BookClubShareRoot")
        let fallback = CKShare(rootRecord: root)
        let error = NSError(domain: CKErrorDomain, code: CKError.serverRejectedRequest.rawValue)

        XCTAssertThrowsError(
            try ShareSaveResultResolver.resolve(
                saveResults: [root.recordID: .failure(error)],
                fallback: fallback
            )
        )
    }

    @MainActor
    func test_subscriptionSaveValidationAcceptsEmptyAndSuccessfulResults() {
        let subscription = CKDatabaseSubscription(subscriptionID: "subscription")
        let results: [CKSubscription.ID: Result<CKSubscription, Error>] = [
            subscription.subscriptionID: .success(subscription)
        ]

        XCTAssertNoThrow(try CloudKitChangeNotifications.validateSubscriptionSaveResults(
            [:], for: subscription.subscriptionID
        ))
        XCTAssertNoThrow(try CloudKitChangeNotifications.validateSubscriptionSaveResults(
            results, for: subscription.subscriptionID
        ))
    }

    @MainActor
    func test_subscriptionSaveValidationThrowsPerSubscriptionFailure() {
        let subscription = CKDatabaseSubscription(subscriptionID: "subscription")
        let error = cloudKitError(.serverRejectedRequest)
        let results: [CKSubscription.ID: Result<CKSubscription, Error>] = [
            subscription.subscriptionID: .failure(error)
        ]

        XCTAssertThrowsError(try CloudKitChangeNotifications.validateSubscriptionSaveResults(
            results, for: subscription.subscriptionID
        )) {
            XCTAssertEqual($0 as NSError, error)
        }
    }

    @MainActor
    func test_subscriptionSaveValidationThrowsAnyReturnedFailure() {
        let requested = CKDatabaseSubscription(subscriptionID: "requested")
        let unexpected = CKDatabaseSubscription(subscriptionID: "unexpected")
        let error = cloudKitError(.permissionFailure)
        let results: [CKSubscription.ID: Result<CKSubscription, Error>] = [
            requested.subscriptionID: .success(requested),
            unexpected.subscriptionID: .failure(error)
        ]

        XCTAssertThrowsError(try CloudKitChangeNotifications.validateSubscriptionSaveResults(
            results, for: requested.subscriptionID
        )) {
            XCTAssertEqual($0 as NSError, error)
        }
    }

    func test_recordSaveReportsRequestedRecordConflictWithServerRecord() {
        let record = CKRecord(recordType: "BookClubShareRoot")
        let otherID = CKRecord.ID(recordName: "other")
        let conflict = NSError(
            domain: CKErrorDomain,
            code: CKError.serverRecordChanged.rawValue,
            userInfo: [CKRecordChangedErrorServerRecordKey: record]
        )

        let results: [CKRecord.ID: Result<CKRecord, Error>] = [
            record.recordID: .failure(conflict),
            otherID: .failure(cloudKitError(.permissionFailure))
        ]
        XCTAssertThrowsError(try CloudKitModifyResultValidator.validate(results, for: record.recordID)) {
            let error = $0 as NSError
            XCTAssertEqual(error.domain, CKErrorDomain)
            XCTAssertEqual(error.code, CKError.serverRecordChanged.rawValue)
            XCTAssertTrue((error.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord) === record)
        }
    }

    func test_recordSaveReportsPermissionFailureEvenWhenRequestedRecordSucceeds() {
        let record = CKRecord(recordType: "BookClubShareRoot")
        let otherID = CKRecord.ID(recordName: "other")
        let denial = cloudKitError(.permissionFailure)
        let results: [CKRecord.ID: Result<CKRecord, Error>] = [
            record.recordID: .success(record),
            otherID: .failure(denial)
        ]

        XCTAssertThrowsError(try CloudKitModifyResultValidator.validate(results, for: record.recordID)) {
            XCTAssertEqual($0 as NSError, denial)
        }
    }

    func test_zoneSaveReportsFailure() {
        let zone = CKRecordZone(zoneName: "club")
        let denial = cloudKitError(.quotaExceeded)
        let results: [CKRecordZone.ID: Result<CKRecordZone, Error>] = [zone.zoneID: .failure(denial)]

        XCTAssertThrowsError(try CloudKitModifyResultValidator.validate(results, for: zone.zoneID)) {
            XCTAssertEqual($0 as NSError, denial)
        }
    }

    func test_zoneDeleteTreatsAlreadyMissingZoneAsSuccessButReportsOtherFailures() {
        let zoneID = CKRecordZone.ID(zoneName: "club")
        let otherID = CKRecordZone.ID(zoneName: "other")
        let missing = cloudKitError(.zoneNotFound)
        let denial = cloudKitError(.permissionFailure)
        let absent: [CKRecordZone.ID: Result<Void, Error>] = [zoneID: .failure(missing)]
        let denied: [CKRecordZone.ID: Result<Void, Error>] = [zoneID: .failure(denial)]
        let mixed = absent.merging([otherID: .failure(denial)]) { _, new in new }

        XCTAssertNoThrow(try CloudKitModifyResultValidator.validate(
            absent, for: zoneID, acceptingFailure: CKZoneAvailability.confirmsRemoval
        ))
        for results in [denied, mixed] {
            XCTAssertThrowsError(try CloudKitModifyResultValidator.validate(
                results, for: zoneID, acceptingFailure: CKZoneAvailability.confirmsRemoval
            )) {
                XCTAssertEqual($0 as NSError, denial)
            }
        }
    }

    func test_modifyValidationAcceptsEmptyAndSuccessfulResults() {
        let record = CKRecord(recordType: "BookClubShareRoot")
        let zone = CKRecordZone(zoneName: "club")
        let recordSaves: [CKRecord.ID: Result<CKRecord, Error>] = [record.recordID: .success(record)]
        let zoneSaves: [CKRecordZone.ID: Result<CKRecordZone, Error>] = [zone.zoneID: .success(zone)]
        let zoneDeletes: [CKRecordZone.ID: Result<Void, Error>] = [zone.zoneID: .success(())]

        for results in [[:], recordSaves] {
            XCTAssertNoThrow(try CloudKitModifyResultValidator.validate(results, for: record.recordID))
        }
        for results in [[:], zoneSaves] {
            XCTAssertNoThrow(try CloudKitModifyResultValidator.validate(results, for: zone.zoneID))
        }
        for results in [[:], zoneDeletes] {
            XCTAssertNoThrow(try CloudKitModifyResultValidator.validate(
                results, for: zone.zoneID, acceptingFailure: CKZoneAvailability.confirmsRemoval
            ))
        }
    }

    private func cloudKitError(_ code: CKError.Code) -> NSError {
        NSError(domain: CKErrorDomain, code: code.rawValue)
    }
}

import CloudKit
import CoreData
import Darwin
import Foundation
import os
import SwiftData

#if DEBUG
@MainActor
enum CloudKitSchemaPrimer {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "CloudKitSchemaPrimer")
    private static let environmentKey = "BOOKLOOM_PRIME_CLOUDKIT_SCHEMA"
    private static let launchArgument = "--prime-cloudkit-schema"
    private static let rootRecordType = "BookClubShareRoot"
    private static var hasRun = false
    private static var privateSyncError: Error?

    /// Registers the SwiftData fields that private iCloud sync uses. Call this
    /// before the app creates its `ModelContainer`, so that only one stack is
    /// syncing with CloudKit while the schema is initialized. `runIfRequested`
    /// reports a failure.
    static func primePrivateSyncSchemaIfRequested() {
        guard isRequested else { return }
        do {
            // Releases the Core Data container before SwiftData sets up its own.
            try autoreleasepool { try primePrivateSyncSchema() }
        } catch {
            privateSyncError = error
        }
    }

    static func runIfRequested() async {
        guard isRequested, !hasRun else { return }
        hasRun = true

        var exitCode: Int32 = 0
        do {
            log("Starting CloudKit Development schema prime")
            if let privateSyncError { throw privateSyncError }
            try await primeShareSchema()
            log("Finished CloudKit Development schema prime")
        } catch {
            exitCode = 1
            log("CloudKit Development schema prime failed: \(CloudKitErrorDescriber.describe(error))", isError: true)
        }

        if ProcessInfo.processInfo.arguments.contains(launchArgument) {
            fflush(stdout)
            fflush(stderr)
            exit(exitCode)
        }
    }

    private static var isRequested: Bool {
        // Never touch CloudKit under XCTest: CI strips entitlements
        // (CODE_SIGNING_ALLOWED=NO), where CKContainer construction traps.
        guard !Features.isRunningTests else { return false }
        return ProcessInfo.processInfo.environment[environmentKey] == "1"
            || ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    private static func primeShareSchema() async throws {
        let container = CKContainer(identifier: BookLoomCloudKit.containerIdentifier)
        let status = try await container.accountStatus()
        guard status == .available else {
            throw PrimeError.iCloudAccountUnavailable(status)
        }

        let db = container.privateCloudDatabase
        let zone = CKRecordZone(zoneName: "\(SchemaPrimeIdentity.cloudZonePrefix)\(UUID().uuidString)")
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])

        let rootID = CKRecord.ID(recordName: "ShareRoot", zoneID: zone.zoneID)
        let root = CKRecord(recordType: rootRecordType, recordID: rootID)
        root["clubName"] = SchemaPrimeIdentity.clubName as CKRecordValue
        root["clubCreatedAt"] = Date.now as CKRecordValue

        let memberRecordID = CKRecord.ID(recordName: "MemberSnapshot-schema-prime", zoneID: zone.zoneID)
        let memberRecord = CKRecord(recordType: "MemberShareSnapshot", recordID: memberRecordID)
        memberRecord.parent = CKRecord.Reference(record: root, action: .none)
        let snapshot = MemberShareSnapshot(
            authorMemberID: "schema-prime",
            authorName: "Schema Prime",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: SchemaPrimeIdentity.clubName,
                createdAt: .now,
                cloudZoneName: zone.zoneID.zoneName,
                shareParticipantCount: 1,
                creatorMemberID: nil,
                adminMemberIDs: nil,
                removedMemberIDs: nil,
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        memberRecord["snapshotData"] = try JSONEncoder().encode(snapshot) as NSData
        memberRecord["snapshotUpdatedAt"] = snapshot.capturedAt as CKRecordValue
        memberRecord["memberID"] = snapshot.authorMemberID as CKRecordValue
        memberRecord["memberName"] = snapshot.authorName as CKRecordValue

        let share = CKShare(rootRecord: root)
        share[CKShare.SystemFieldKey.title] = "Book Club: \(SchemaPrimeIdentity.clubName)" as CKRecordValue
        share.publicPermission = .none

        _ = try await db.modifyRecords(saving: [root, memberRecord, share], deleting: [])
        log("Saved CKShare schema-prime records in zone \(zone.zoneID.zoneName)")
    }

    /// Core Data uploads a filled-in record of each model type and then deletes
    /// it. A temporary store keeps the person's library out of it.
    private static func primePrivateSyncSchema() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudKitSchemaPrimer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: BookLoomApp.modelTypes) else {
            throw PrimeError.modelUnavailable
        }
        let description = NSPersistentStoreDescription(url: directory.appendingPathComponent("schema.store"))
        description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
            containerIdentifier: BookLoomCloudKit.containerIdentifier
        )
        description.shouldAddStoreAsynchronously = false
        let container = NSPersistentCloudKitContainer(name: "CloudKitSchemaPrimer", managedObjectModel: model)
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        // Unload even on failure, so this container stops syncing.
        defer {
            let coordinator = container.persistentStoreCoordinator
            coordinator.persistentStores.forEach { try? coordinator.remove($0) }
        }
        try container.initializeCloudKitSchema()
        log("Registered the private iCloud sync schema")
    }

    private static func log(_ message: String, isError: Bool = false) {
        if isError {
            logger.error("\(message, privacy: .public)")
        } else {
            logger.info("\(message, privacy: .public)")
        }
    }
}

private enum PrimeError: LocalizedError {
    case iCloudAccountUnavailable(CKAccountStatus)
    case modelUnavailable

    var errorDescription: String? {
        switch self {
        case .iCloudAccountUnavailable(let status):
            return "iCloud account is not available for schema prime: \(status)"
        case .modelUnavailable:
            return "Couldn't build the Core Data model for schema prime"
        }
    }
}
#endif

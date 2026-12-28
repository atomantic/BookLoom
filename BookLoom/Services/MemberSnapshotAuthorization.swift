import CloudKit
import Foundation

struct MemberSnapshotProvenance: Equatable, Sendable {
    let recordName: String
    let creatorUserRecordName: String?
    let lastModifiedUserRecordName: String?
    /// CloudKit's server-assigned modification time. This lets the owner
    /// distinguish a freshly republished snapshot after re-invitation from a
    /// legacy record that merely survived an earlier removal.
    let modificationDate: Date?

    init(
        recordName: String,
        creatorUserRecordName: String?,
        lastModifiedUserRecordName: String?,
        modificationDate: Date? = nil
    ) {
        self.recordName = recordName
        self.creatorUserRecordName = creatorUserRecordName
        self.lastModifiedUserRecordName = lastModifiedUserRecordName
        self.modificationDate = modificationDate
    }
}

struct ProvenancedMemberSnapshot: Equatable, Sendable {
    let snapshot: MemberShareSnapshot
    let provenance: MemberSnapshotProvenance
}

struct MemberSnapshotBatch: Equatable, Sendable {
    let ownerUserRecordName: String
    /// Stable CloudKit identity for the account performing this fetch. System
    /// record metadata may use `CKCurrentUserDefaultName` for this identity,
    /// while CKShare participants and persisted bindings use its stable name.
    let currentUserRecordName: String?
    /// CloudKit identities the owner has explicitly admitted to the private
    /// share. An unbound snapshot can be enrolled only for one of these users.
    let approvedParticipantUserRecordNames: Set<String>
    let snapshots: [ProvenancedMemberSnapshot]
    /// Accepted participant count read from the same share as `snapshots`.
    /// Nil when the fetch did not read a share.
    let acceptedParticipantCount: Int?

    init(
        ownerUserRecordName: String,
        currentUserRecordName: String? = nil,
        approvedParticipantUserRecordNames: Set<String>,
        snapshots: [ProvenancedMemberSnapshot],
        acceptedParticipantCount: Int? = nil
    ) {
        self.ownerUserRecordName = ownerUserRecordName
        self.currentUserRecordName = currentUserRecordName
        self.approvedParticipantUserRecordNames = approvedParticipantUserRecordNames
        self.snapshots = snapshots
        self.acceptedParticipantCount = acceptedParticipantCount
    }
}

struct MemberSnapshotAuthorizationResult: Equatable, Sendable {
    let snapshots: [MemberShareSnapshot]
    let bindings: [String: String]
    /// Owner-authorized removal tombstones that can be retired because the
    /// same CloudKit identity has explicitly rejoined the share. Empty on
    /// participant devices so only the share owner can reactivate membership.
    let reactivatedMemberIDs: Set<String>
    /// Owner-authorized admin designations whose bound CloudKit identity is
    /// no longer an accepted share participant. Empty on participant devices
    /// so only the share owner prunes and republishes `adminMemberIDs`.
    let retiredAdminMemberIDs: Set<String>
    /// Authenticated members whose records are temporarily absent from this
    /// query result. The merge may import verified records that are present,
    /// but must preserve locally cached contributions from these authors until
    /// their snapshots return or the owner explicitly removes them.
    let missingMemberIDs: Set<String>
    let rejectedRecordNames: [String]
    let bindingsChanged: Bool
    let isTrustEstablished: Bool
}

struct MemberSnapshotAuthorizationError: LocalizedError, Equatable, Sendable {
    let rejectedRecordNames: [String]

    var errorDescription: String? {
        if rejectedRecordNames.isEmpty {
            return "The shared club has no provenance-verified owner snapshot yet. No local data was changed."
        }
        return "The shared club contains unauthenticated member snapshots (\(rejectedRecordNames.joined(separator: ", "))). No local data was changed."
    }
}

enum MemberSnapshotAuthorization {
    private static let recordPrefix = "MemberSnapshot-"

    private struct CheckedEnvelope {
        let envelope: ProvenancedMemberSnapshot
        let isStructurallyValid: Bool
    }

    private struct OwnerTrust {
        let envelope: ProvenancedMemberSnapshot
        let userRecordName: String
        let approvedParticipantUserRecordNames: Set<String>
        let creatorMemberID: String
        let adminMemberIDs: Set<String>
        let removedMemberIDs: Set<String>
        let isLegacyBindingMigration: Bool
    }

    /// Authenticate CloudKit records before their decoded payloads reach the
    /// merge engine. The share owner signs the member-to-CloudKit-user mapping
    /// through ClubMeta; only the owner may extend that mapping during sync.
    static func authorize(
        _ batch: MemberSnapshotBatch,
        existingBindings: [String: String],
        isShareOwner: Bool
    ) -> MemberSnapshotAuthorizationResult {
        // CloudKit uses `CKCurrentUserDefaultName` in record system fields when
        // the creator/modifier is the account performing the fetch. CKShare
        // participant identities and our persisted binding map use the stable
        // user record name instead. Normalize that database-relative alias at
        // the trust boundary before making any provenance comparisons.
        let snapshots = normalizeCurrentUserAliases(
            batch.snapshots,
            currentUserRecordName: batch.currentUserRecordName
        ).map { envelope in
            CheckedEnvelope(envelope: envelope, isStructurallyValid: isStructurallyValid(envelope))
        }
        let ownerUserRecordName = normalizeCurrentUserAlias(
            batch.ownerUserRecordName,
            currentUserRecordName: batch.currentUserRecordName
        )
        let approvedParticipantUserRecordNames = Set(
            batch.approvedParticipantUserRecordNames.map {
                normalizeCurrentUserAlias(
                    $0,
                    currentUserRecordName: batch.currentUserRecordName
                )
            }
        )
        let verifiedOwnerEnvelopes = snapshots.filter { checked in
            checked.isStructurallyValid && checked.envelope.provenance.creatorUserRecordName == ownerUserRecordName
        }.map(\.envelope)
        let ownerEnvelope = verifiedOwnerEnvelopes
            .filter { $0.snapshot.clubMeta != nil }
            .max { $0.snapshot.clubMetaVersion < $1.snapshot.clubMetaVersion }

        guard let ownerEnvelope, let ownerMeta = ownerEnvelope.snapshot.clubMeta else {
            return MemberSnapshotAuthorizationResult(
                snapshots: [],
                bindings: isShareOwner ? existingBindings : [:],
                reactivatedMemberIDs: [],
                retiredAdminMemberIDs: [],
                missingMemberIDs: [],
                rejectedRecordNames: snapshots.map(\.envelope.provenance.recordName),
                bindingsChanged: false,
                isTrustEstablished: false
            )
        }

        let owner = OwnerTrust(
            envelope: ownerEnvelope,
            userRecordName: ownerUserRecordName,
            approvedParticipantUserRecordNames: approvedParticipantUserRecordNames,
            creatorMemberID: ownerMeta.creatorMemberID?.trimmedOrNil ?? ownerEnvelope.snapshot.authorMemberID,
            adminMemberIDs: Set((ownerMeta.adminMemberIDs ?? []).filter { !$0.isEmpty }),
            removedMemberIDs: Set(ownerMeta.removedMemberIDs ?? []),
            isLegacyBindingMigration: ownerMeta.memberIdentityBindings == nil
        )
        var bindings = initialBindings(
            for: verifiedOwnerEnvelopes,
            ownerUserRecordName: owner.userRecordName,
            ownerMeta: ownerMeta,
            existingBindings: existingBindings,
            isShareOwner: isShareOwner
        )
        let (retiredBindingMemberIDs, departedAdminMemberIDs) = retireDepartedBindings(&bindings, owner: owner)

        // Records left behind by users who are no longer share participants are
        // inert legacy data. Ignoring them lets public-share migration and the
        // normal Leave Club flow converge without weakening checks on records
        // written by identities that still have access.
        let activeEnvelopes = snapshots.filter { checked in
            let envelope = checked.envelope
            return envelope.provenance.creatorUserRecordName == owner.userRecordName
                || envelope.provenance.creatorUserRecordName
                    .map(owner.approvedParticipantUserRecordNames.contains) == true
        }
        let (reactivatedMemberIDs, staleReinviteRecordNames) = isShareOwner
            ? enrollOwnerParticipants(
                activeEnvelopes.filter(\.isStructurallyValid).map(\.envelope),
                bindings: &bindings,
                owner: owner,
                retiredBindingMemberIDs: retiredBindingMemberIDs
            )
            : (Set<String>(), Set<String>())

        let effectiveRemovedMemberIDs = owner.removedMemberIDs.subtracting(reactivatedMemberIDs)
        let authorizedAdmins = authorizedAdminMemberIDs(
            owner: owner,
            bindings: bindings,
            departedAdminMemberIDs: departedAdminMemberIDs,
            effectiveRemovedMemberIDs: effectiveRemovedMemberIDs
        )
        let (accepted, rejected, missingMemberIDs) = partitionEnvelopes(
            activeEnvelopes,
            bindings: bindings,
            ownerUserRecordName: owner.userRecordName,
            authorizedAdmins: authorizedAdmins,
            effectiveRemovedMemberIDs: effectiveRemovedMemberIDs,
            staleReinviteRecordNames: staleReinviteRecordNames
        )

        return MemberSnapshotAuthorizationResult(
            snapshots: accepted,
            bindings: bindings,
            reactivatedMemberIDs: reactivatedMemberIDs,
            retiredAdminMemberIDs: isShareOwner ? departedAdminMemberIDs : [],
            missingMemberIDs: missingMemberIDs,
            rejectedRecordNames: rejected,
            bindingsChanged: bindings != existingBindings,
            isTrustEstablished: true
        )
    }

    private static func initialBindings(
        for verifiedOwnerEnvelopes: [ProvenancedMemberSnapshot],
        ownerUserRecordName: String,
        ownerMeta: MemberShareSnapshot.ClubMeta,
        existingBindings: [String: String],
        isShareOwner: Bool
    ) -> [String: String] {
        let publishedBindings = bindingDictionary(ownerMeta.memberIdentityBindings ?? [])
        var bindings = isShareOwner ? existingBindings : publishedBindings
        if isShareOwner {
            for (memberID, userRecordName) in publishedBindings where bindings[memberID] == nil {
                bindings[memberID] = userRecordName
            }
        }

        // The provenance-verified owner snapshot bootstraps legacy shares that
        // predate the binding field. This never trusts a payload-only identity.
        // CloudKit may represent the current database owner with its default
        // alias on the owner's device and with the stable user record name on
        // participants' devices. Normalize the owner binding to the trusted
        // CKShare owner identity visible to this fetch instead of persisting a
        // cross-database alias comparison.
        // One Apple ID can use BookLoom on multiple devices, each with its own
        // local member ID and owner-authored snapshot. Bind every structurally
        // valid record created by the CKShare owner, not only whichever owner
        // metadata envelope won the version comparison.
        for envelope in verifiedOwnerEnvelopes {
            bindings[envelope.snapshot.authorMemberID] = ownerUserRecordName
        }

        return bindings
    }

    private static func retireDepartedBindings(
        _ bindings: inout [String: String],
        owner: OwnerTrust
    ) -> (retiredBindingMemberIDs: Set<String>, departedAdminMemberIDs: Set<String>) {
        // A participant who voluntarily left (or was removed directly in the
        // system sharing UI) no longer has authority in this share. Retire that
        // identity's active bindings and record any admin designations tied to
        // those departed identities so the owner prunes and republishes them.
        // Deliberate in-app removals retain their tombstone bindings, however,
        // so a future accepted invitation can be proven to belong to the same
        // CloudKit identity and so every device ID for that removed person
        // remains suppressed in the meantime.
        // The owner binding remains anchored to the provenance-verified share
        // owner even if CloudKit omits the owner from the participant array.
        var retiredBindingMemberIDs = Set<String>()
        var departedAdminMemberIDs = Set<String>()
        var retainedBindings: [String: String] = [:]
        retainedBindings.reserveCapacity(bindings.count)
        for (memberID, userRecordName) in bindings {
            let isRetained = owner.removedMemberIDs.contains(memberID)
                || memberID == owner.envelope.snapshot.authorMemberID
                || userRecordName == owner.userRecordName
                || owner.approvedParticipantUserRecordNames.contains(userRecordName)
            if isRetained {
                retainedBindings[memberID] = userRecordName
            } else {
                retiredBindingMemberIDs.insert(memberID)
                if owner.adminMemberIDs.contains(memberID), memberID != owner.creatorMemberID {
                    departedAdminMemberIDs.insert(memberID)
                }
            }
        }
        bindings = retainedBindings

        return (retiredBindingMemberIDs, departedAdminMemberIDs)
    }

    private static func enrollOwnerParticipants(
        _ activeStructurallyValid: [ProvenancedMemberSnapshot],
        bindings: inout [String: String],
        owner: OwnerTrust,
        retiredBindingMemberIDs: Set<String>
    ) -> (reactivatedMemberIDs: Set<String>, staleReinviteRecordNames: Set<String>) {
        var reactivatedMemberIDs = Set<String>()
        var staleReinviteRecordNames = Set<String>()
        var freshGenerationMemberIDsByUser: [String: Set<String>] = [:]

        // The owner adding a specified CloudKit participant is the approval
        // handshake for that Apple ID. Only a pristine record from an
        // accepted participant may introduce a fresh local member ID. A
        // retained tombstone can be reactivated only by its original bound
        // CloudKit user. For build-63-and-earlier removals that discarded
        // that binding, an exact-ID recovery additionally requires a
        // server-dated record newer than the owner's removal metadata.
        for envelope in activeStructurallyValid
        where envelope.provenance.creatorUserRecordName != owner.userRecordName {
            let memberID = envelope.snapshot.authorMemberID
            guard let creator = envelope.provenance.creatorUserRecordName,
                  owner.approvedParticipantUserRecordNames.contains(creator),
                  envelope.snapshot.clubMeta == nil else { continue }

            // Non-owner participants may never claim the club creator's
            // member ID or a member ID whose binding was just retired for a
            // departed participant.
            guard memberID != owner.creatorMemberID,
                  !retiredBindingMemberIDs.contains(memberID) else { continue }

            let matchingTombstones = owner.removedMemberIDs.filter { bindings[$0] == creator }
            let isLegacyRemovedID = owner.removedMemberIDs.contains(memberID) && bindings[memberID] == nil
            if (!matchingTombstones.isEmpty || isLegacyRemovedID),
               !isFreshReinvite(envelope, newerThan: owner.envelope) {
                // Re-accepting a CKShare can expose a record that survived
                // the previous removal. It is authenticated but belongs to
                // the retired membership generation, so ignore it until
                // that participant actually republishes after rejoining.
                staleReinviteRecordNames.insert(envelope.provenance.recordName)
                continue
            }

            if let boundCreator = bindings[memberID] {
                guard boundCreator == creator else { continue }
            } else if !owner.isLegacyBindingMigration, owner.adminMemberIDs.contains(memberID) {
                // On schema v5+ shares (where ownerMeta already publishes
                // identity bindings), an unbound admin ID cannot be claimed
                // by a non-owner participant. Only legacy v1-v4 migration
                // may enroll an unbound admin ID for an approved participant.
                continue
            } else {
                bindings[memberID] = creator
            }

            // A returning person may publish under the same device ID or a
            // new one. Clear every tombstone authenticated to that CloudKit
            // identity, but never restore their old admin designation.
            reactivatedMemberIDs.formUnion(matchingTombstones)
            if isLegacyRemovedID {
                reactivatedMemberIDs.insert(memberID)
            }
            if !matchingTombstones.isEmpty || isLegacyRemovedID {
                freshGenerationMemberIDsByUser[creator, default: []].insert(memberID)
            }
        }

        // Start a fresh membership generation for each reactivated person:
        // retain only device IDs whose records are present and valid now.
        // Otherwise clearing an old tombstone would immediately turn an
        // absent pre-removal device into a missing-bound-record failure.
        let reactivatedUsers = Set(reactivatedMemberIDs.compactMap { bindings[$0] })
        if !reactivatedUsers.isEmpty {
            bindings = bindings.filter { memberID, userRecordName in
                !reactivatedUsers.contains(userRecordName)
                    || freshGenerationMemberIDsByUser[userRecordName]?.contains(memberID) == true
            }
        }

        return (reactivatedMemberIDs, staleReinviteRecordNames)
    }

    private static func authorizedAdminMemberIDs(
        owner: OwnerTrust,
        bindings: [String: String],
        departedAdminMemberIDs: Set<String>,
        effectiveRemovedMemberIDs: Set<String>
    ) -> Set<String> {
        let effectiveRemovedUsers = Set(effectiveRemovedMemberIDs.compactMap { bindings[$0] })
            .subtracting([owner.userRecordName])
        let directAuthorizedAdmins = owner.adminMemberIDs
            .subtracting(departedAdminMemberIDs)
            .filter { memberID in
                !effectiveRemovedMemberIDs.contains(memberID)
                    && !(bindings[memberID].map(effectiveRemovedUsers.contains) ?? false)
            }
            .union([owner.creatorMemberID])
        var authorizedAdminUsers = Set(directAuthorizedAdmins.compactMap { bindings[$0] })
        authorizedAdminUsers.insert(owner.userRecordName)
        return directAuthorizedAdmins.union(
            bindings.compactMap { memberID, userRecordName in
                guard authorizedAdminUsers.contains(userRecordName),
                      !effectiveRemovedMemberIDs.contains(memberID),
                      !effectiveRemovedUsers.contains(userRecordName) else { return nil }
                return memberID
            }
        )
    }

    private static func partitionEnvelopes(
        _ activeEnvelopes: [CheckedEnvelope],
        bindings: [String: String],
        ownerUserRecordName: String,
        authorizedAdmins: Set<String>,
        effectiveRemovedMemberIDs: Set<String>,
        staleReinviteRecordNames: Set<String>
    ) -> (accepted: [MemberShareSnapshot], rejected: [String], missingMemberIDs: Set<String>) {
        let eligibleEnvelopes = activeEnvelopes.filter { checked in
            !effectiveRemovedMemberIDs.contains(checked.envelope.snapshot.authorMemberID)
                && !staleReinviteRecordNames.contains(checked.envelope.provenance.recordName)
        }
        let eligibleStructurallyValid = eligibleEnvelopes.filter(\.isStructurallyValid).map(\.envelope)
        let presentMemberIDs = Set(eligibleStructurallyValid.map { $0.snapshot.authorMemberID })
        let missingMemberIDs = Set(bindings.keys.filter {
            !effectiveRemovedMemberIDs.contains($0) && !presentMemberIDs.contains($0)
        })
        let collidingRecordNames = stableObjectOwnershipCollisions(in: eligibleStructurallyValid)

        var accepted: [MemberShareSnapshot] = []
        var rejected: [String] = []
        for checked in eligibleEnvelopes {
            let envelope = checked.envelope
            let snapshot = envelope.snapshot
            let creator = envelope.provenance.creatorUserRecordName
            let isBound = creator != nil && bindings[snapshot.authorMemberID] == creator
            let ownsMeta = snapshot.clubMeta == nil || creator == ownerUserRecordName
            if checked.isStructurallyValid, isBound, ownsMeta {
                accepted.append(strippingUnauthorizedNameProposal(
                    from: snapshot,
                    authorizedAdmins: authorizedAdmins
                ))
            } else {
                rejected.append(envelope.provenance.recordName)
            }
        }
        rejected.append(contentsOf: collidingRecordNames)
        rejected = Array(Set(rejected)).sorted()

        return (accepted, rejected, missingMemberIDs)
    }

    private static func normalizeCurrentUserAliases(
        _ snapshots: [ProvenancedMemberSnapshot],
        currentUserRecordName: String?
    ) -> [ProvenancedMemberSnapshot] {
        guard let currentUserRecordName = currentUserRecordName?.trimmedOrNil,
              currentUserRecordName != CKCurrentUserDefaultName else {
            return snapshots
        }

        let normalize: (String?) -> String? = { recordName in
            recordName == CKCurrentUserDefaultName ? currentUserRecordName : recordName
        }
        return snapshots.map { envelope in
            ProvenancedMemberSnapshot(
                snapshot: envelope.snapshot,
                provenance: MemberSnapshotProvenance(
                    recordName: envelope.provenance.recordName,
                    creatorUserRecordName: normalize(envelope.provenance.creatorUserRecordName),
                    lastModifiedUserRecordName: normalize(envelope.provenance.lastModifiedUserRecordName),
                    modificationDate: envelope.provenance.modificationDate
                )
            )
        }
    }

    /// Also used by the CloudKit layer, which compares record creators against
    /// share identities before any payload is decoded.
    static func normalizeCurrentUserAlias(
        _ recordName: String,
        currentUserRecordName: String?
    ) -> String {
        guard recordName == CKCurrentUserDefaultName,
              let currentUserRecordName = currentUserRecordName?.trimmedOrNil else {
            return recordName
        }
        return currentUserRecordName
    }

    /// Re-accepting a participant proves current share access, but an old record
    /// may have survived the prior removal. Require a server-side rewrite after
    /// the owner snapshot carrying the tombstone before treating that record as
    /// a new membership generation. This also authenticates exact-ID recovery
    /// for legacy removals that did not preserve an identity binding. CloudKit
    /// server dates avoid trusting device clock skew; capture times remain a
    /// compatibility fallback for old/test records without hydrated metadata.
    private static func isFreshReinvite(
        _ envelope: ProvenancedMemberSnapshot,
        newerThan ownerEnvelope: ProvenancedMemberSnapshot
    ) -> Bool {
        let candidateDate = envelope.provenance.modificationDate ?? envelope.snapshot.capturedAt
        let ownerDate = ownerEnvelope.provenance.modificationDate
            ?? ownerEnvelope.snapshot.clubMetaVersion
        return candidateDate > ownerDate
    }

    /// A stable base-object ID belongs to exactly one authenticated snapshot
    /// author. References such as votes and RSVPs may target another member's
    /// object, but submissions, prompts, polls, and meetings may not redefine it.
    private static func stableObjectOwnershipCollisions(
        in envelopes: [ProvenancedMemberSnapshot]
    ) -> [String] {
        var owners: [String: (memberID: String, recordName: String)] = [:]
        var rejected = Set<String>()
        for envelope in envelopes {
            let memberID = envelope.snapshot.authorMemberID
            let recordName = envelope.provenance.recordName
            let keys = envelope.snapshot.submissions.map { "submission:\($0.selectionID.trimmed)" }
                + envelope.snapshot.prompts.map { "prompt:\($0.promptID.trimmed)" }
                + envelope.snapshot.polls.map { "poll:\($0.pollID.trimmed)" }
                + envelope.snapshot.meetings.map { "meeting:\($0.meetingID.trimmed)" }
            for key in keys {
                if let prior = owners[key], prior.memberID != memberID {
                    rejected.insert(prior.recordName)
                    rejected.insert(recordName)
                } else {
                    owners[key] = (memberID, recordName)
                }
            }
        }
        return rejected.sorted()
    }

    private static func isStructurallyValid(_ envelope: ProvenancedMemberSnapshot) -> Bool {
        let provenance = envelope.provenance
        guard let creator = provenance.creatorUserRecordName,
              creator == provenance.lastModifiedUserRecordName,
              provenance.recordName == recordPrefix + envelope.snapshot.authorMemberID else {
            return false
        }
        return envelope.snapshot.hasValidStableObjectIDs && hasSelfAttributedPayload(envelope.snapshot)
    }

    private static func hasSelfAttributedPayload(_ snapshot: MemberShareSnapshot) -> Bool {
        let author = snapshot.authorMemberID
        guard !author.isEmpty else { return false }
        return snapshot.submissions.allSatisfy { $0.submittedByMemberID == author }
            && (snapshot.detailsOverrides ?? []).allSatisfy { $0.actorMemberID == author }
            && (snapshot.deletedSubmissions ?? []).allSatisfy { $0.actorMemberID == author }
            && (snapshot.deletedItems ?? []).allSatisfy { $0.actorMemberID == author }
            && snapshot.ratings.allSatisfy { $0.memberID == author }
            && snapshot.notes.allSatisfy { $0.memberID == author }
            && snapshot.prompts.allSatisfy { $0.createdByMemberID == author }
            && snapshot.polls.allSatisfy { $0.createdByMemberID == author }
            && (snapshot.pollOverrides ?? []).allSatisfy { $0.actorMemberID == author }
            && snapshot.votes.allSatisfy { $0.memberID == author }
            && snapshot.meetings.allSatisfy { $0.hostMemberID == author }
            && (snapshot.meetingOverrides ?? []).allSatisfy { $0.actorMemberID == author }
            && snapshot.rsvps.allSatisfy { $0.memberID == author }
            && (snapshot.nameProposal == nil || snapshot.nameProposal?.proposerMemberID == author)
    }

    /// A non-admin can carry a stale rename proposal immediately after being
    /// removed and re-invited. The proposal is optional authority, not proof of
    /// the rest of the self-authored payload, so strip it while retaining the
    /// verified contributions. The merge engine independently checks proposer
    /// authority before applying any rename.
    private static func strippingUnauthorizedNameProposal(
        from snapshot: MemberShareSnapshot,
        authorizedAdmins: Set<String>
    ) -> MemberShareSnapshot {
        guard snapshot.nameProposal != nil,
              !authorizedAdmins.contains(snapshot.authorMemberID) else {
            return snapshot
        }
        return MemberShareSnapshot(
            schemaVersion: snapshot.schemaVersion,
            capturedAt: snapshot.capturedAt,
            authorMemberID: snapshot.authorMemberID,
            authorName: snapshot.authorName,
            clubMeta: snapshot.clubMeta,
            nameProposal: nil,
            submissions: snapshot.submissions,
            statusOverrides: snapshot.statusOverrides,
            detailsOverrides: snapshot.detailsOverrides ?? [],
            deletedSubmissions: snapshot.deletedSubmissions ?? [],
            deletedItems: snapshot.deletedItems ?? [],
            ratings: snapshot.ratings,
            notes: snapshot.notes,
            prompts: snapshot.prompts,
            polls: snapshot.polls,
            pollOverrides: snapshot.pollOverrides ?? [],
            votes: snapshot.votes,
            meetings: snapshot.meetings,
            meetingOverrides: snapshot.meetingOverrides ?? [],
            rsvps: snapshot.rsvps
        )
    }

    private static func bindingDictionary(
        _ bindings: [MemberShareSnapshot.MemberIdentityBinding]
    ) -> [String: String] {
        var result: [String: String] = [:]
        var conflicts = Set<String>()
        for binding in bindings where !binding.memberID.isEmpty && !binding.cloudKitUserRecordName.isEmpty {
            if let existing = result[binding.memberID], existing != binding.cloudKitUserRecordName {
                conflicts.insert(binding.memberID)
            } else {
                result[binding.memberID] = binding.cloudKitUserRecordName
            }
        }
        for memberID in conflicts { result.removeValue(forKey: memberID) }
        return result
    }
}

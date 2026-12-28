# CloudKit Sharing Runbook

## Current State

- The app has the iCloud container entitlement for `iCloud.net.shadowpuppet.PlotLoom`.
- `CKSharingSupported` is generated into the built iOS and macOS `Info.plist` files from `project.yml`.
- `CloudKitSharingService` creates a `BookClubShareRoot` record in a custom zone, saves a `CKShare`, and returns the created share even on OS builds that omit the `CKShare` from `modifyRecords` save results.
- Each member snapshot is authenticated against CloudKit's immutable creator and latest-modifier system fields before merge. The owner publishes the canonical member-ID-to-CloudKit-user binding map in schema v5 `ClubMeta`.
- New shares are private, read/write collaborations. iOS and macOS use the system CloudKit sharing UI to add specified recipients; BookLoom no longer distributes a reusable public write link.
- Cover images are not stored in the share snapshot or SwiftData for new writes. Shared snapshots carry cover URLs, and `BookCoverCache` stores fetched image bytes in each device's local Caches directory.
- Shared clubs refresh from the share root on club list/home load and publish a new snapshot after proposals, ratings, notes, prompts, meetings, RSVPs, polls, votes, and winner promotion changes. A sync with nothing new skips that upload: it compares the local snapshot with the downloaded copy of this member's record, ignoring capture time and row order.
- On a fresh install, incoming share callbacks remain buffered until onboarding has established a non-empty member identity and startup cleanup is complete. Accepted-zone restoration (which skips active local clubs with a matching owner and zone, and restores missing or inactive ones), subscriptions, and Club synchronization begin only after that gate opens.
- `InviteLoadError` maps common CloudKit auth and network failures into user-actionable states.

## Production Checklist

Run this before every release that adds a stored property or changes the sharing records. CloudKit doesn't create record types or fields on demand in Production, so records that carry a missing field fail to upload.

1. From Xcode, run a Development-signed Debug build on a device or Mac signed in to iCloud, with the `--prime-cloudkit-schema` launch argument (Edit Scheme > Run > Arguments). It initializes the SwiftData schema, saves the sharing records, and exits with status 0 on success. Failures are logged under the `CloudKitSchemaPrimer` category. A TestFlight build can't do this: it uses the Production environment and doesn't include the primer.
2. Open CloudKit Console for `iCloud.net.shadowpuppet.PlotLoom`. In the Development schema, confirm `BookClubShareRoot` has `clubName` and `clubCreatedAt`, and `MemberShareSnapshot` has `snapshotData`, `snapshotUpdatedAt`, `memberID`, and `memberName`.
3. Also in the Development schema, check that each stored property added in `BookLoom/Models` since the last release has a matching `CD_` field on its `CD_` record type, such as `CD_mirrorKey` on `CD_BookClub`. These records sync a person's own devices.
4. Use Deploy Schema Changes to promote the schema to Production. Then switch the Console to Production and confirm the new fields appear before uploading a release.
5. Re-archive after schema/capability changes so signing profiles are refreshed.
6. Smoke-test with two Apple IDs:
   - Owner creates a club and opens Invite Members.
   - Recipient accepts the invite from the share link.
   - Owner and recipient each add a proposal, rating, and note.
   - Both devices verify the same club data after relaunch.
   - Owner removes the recipient, re-invites the same Apple ID, and verifies the returning member syncs again without regaining any former admin role.

## Authorization and legacy migration

- A snapshot record is accepted only when its record name matches its claimed `authorMemberID`, its CloudKit creator and latest modifier are the same user, and the owner-published binding maps that member ID to that CloudKit user. Before those checks, BookLoom resolves CloudKit's database-relative `CKCurrentUserDefaultName` system-field alias to the current account's stable user record ID.
- Each install has its own member ID. A club that has never been shared can hold rows from the owner's other devices or earlier installs, so the first share reassigns them to the sharing device's ID before any snapshot exists. A club that has been shared is never rewritten. A refresh or a re-accepted share keeps rows whose author ID neither the previous nor the new binding map names, unless that ID was removed, because that device has not published yet. Departed members are in the previous map, so their rows are still cleared.
- The owner enrolls a new member ID only when its CloudKit creator is an accepted participant the owner added to the private share; privileged or previously bound IDs cannot be claimed by a different identity. Stable submission, prompt, poll, or meeting IDs claimed by multiple active authors still fail the entire merge. A temporarily missing record from an already-bound current participant no longer blocks unrelated verified changes: cached contributions from that author are preserved until their record returns or the owner explicitly removes them.
- In-app removal retains the authenticated member-to-CloudKit-user binding as a tombstone after access and snapshots are revoked. If that same CloudKit identity later accepts a new invitation, only a provenance-valid record modified after the owner's removal metadata can start the fresh membership generation; any surviving pre-removal record stays inert. The owner then retires all of that person's removal tombstones, prunes absent pre-removal device IDs, and republishes clean metadata. Rejoining never restores an old admin role.
- Every member-scoped identity inside the payload must match the authenticated snapshot author. Club metadata, the admin list, and removals are accepted only from the CloudKit share owner. A rename proposal is applied only for the creator or a current owner-designated admin; a stale proposal from a removed and re-invited former admin is stripped without discarding their otherwise verified contributions.
- Status, details, and deletion overrides remain collaborative operations available to any verified member, but actor fields cannot impersonate another member.
- Only the creator of a meeting, poll, or discussion prompt can delete it. Their snapshot carries a `deletedItems` marker, honored only when its author is the same CloudKit user as the item's creator, so a record still published by the creator's other device cannot restore the item. Older app versions ignore the marker and remove the item only when the publishing device that created it omits it.
- On an existing schema v1-v4 share, the provenance-verified owner snapshot is the trust root. When the owner next syncs, BookLoom enrolls intact records from accepted private participants whose creator and latest modifier agree, then republishes the binding map. Other participants ignore unbound records until that owner update arrives. Owner metadata uses its own mutation clock (and legacy snapshots fall back to capture time) so merely recapturing stale state on another owner device cannot roll back admin, removal, binding, or name changes.
- Existing public shares are not converted silently. The owner sees an explicit migration screen explaining that public participants will be disconnected and need new specified-recipient invitations. Their already-published records remain in the owner's shared hierarchy but are inert while their CloudKit identities are no longer accepted participants. A normal Leave Club likewise retires that participant's bindings without blocking everyone else's sync. Records from non-participants are skipped before decoding, so even a malformed one cannot block sync, and in-app removal also deletes every snapshot record the removed CloudKit user created, under any record name.
- CloudKit removes public participants when a share's `publicPermission` changes to `.none`; this is why migration requires confirmation and re-invitation. New shares start at `.none` and never enter this legacy state.

## Important Validation Boundary

SwiftData `.automatic` CloudKit sync still handles a person's private database sync. Cross-account collaboration uses one authenticated `MemberShareSnapshot` record per member, tied to the CKShare root. Clients reject a batch when owner trust is missing or a present record fails provenance checks. If a bound record is temporarily absent, they merge the verified records that are present while protecting that author's cached rows from deletion. Each member's self-attributed contributions otherwise reconcile by stable IDs and operation timestamps. The two-account TestFlight smoke test should verify:

- accepted invites show the real club name, current read, proposals, history, meetings, polls, ratings, notes, prompts, and locally cached cover images after onboarding;
- edits from both owner and recipient publish and refresh after navigating away/back or relaunching;
- concurrent edits from different members remain present after both clients refresh; competing operations on the same item resolve by their documented timestamps without corrupting or dropping unrelated contributions.

<p align="center">
  <img src="docs/app-icon.png" alt="BookLoom app icon" width="128" height="128">
</p>

# BookLoom

Book club companion for picking, tracking, rating, and noting your group's reads — like a potluck where everyone brings a book and the loom weaves the picks together.

iOS + macOS, SwiftUI + SwiftData, synced via iCloud.

**[Download on the App Store](https://apps.apple.com/us/app/bookloom-book-club-planner/id6765790616)** · **[bookloom.shadowpuppet.net](https://bookloom.shadowpuppet.net)**

## Status

Core flows implemented:

- Local member identity (your display name, stored in UserDefaults)
- Create a book club
- Submit books to the proposal pool
- Random picker — promotes a proposed book to "currently reading" and archives the previous one
- Ranked selection polls for choosing the next book
- Meeting scheduling with RSVPs, agenda, and local reminder scheduling
- Past meeting history
- BookLoom Wrap annual recaps with iCloud delivery, shareable cards, and text
- Per-member 1–5 star ratings
- Per-member notes per book
- Starter and custom discussion prompts with Discussion Mode
- Creators can delete their own meetings, polls, and custom prompts
- iCloud invite path (CKShare-based group sharing)
- Cover and metadata lookup by ISBN

Not yet implemented (see `PLAN.md`):

- Export / import club history

## BookLoom Wrap

Open **Club → BookLoom Wrap** to explore your year in a full-screen story. Swipe between chapters, use the arrows, or press Play to advance every seven seconds. On Mac, you can also use the arrow keys and Escape. Years with sparse activity skip empty chapters. Reduce Motion keeps the artwork still. Autoplay is unavailable with Reduce Motion, VoiceOver or accessibility text sizes.

Use the share icon to jump straight to the final recap, or select Replay there to start again. Choose **Share Card** or **Share Text** to send it using the system share sheet. Owners of iCloud-shared clubs can also confirm **Send to Club**. That publishes one edition to the club, replacing the previous shared edition. There is no scheduled broadcast.

Members see the latest edition on their next sync, including when they join later. **Settings → Notifications → BookLoom Wrap** controls alerts. First imports and identical retries stay quiet. Offline sends are saved locally for the next publish. Sample mode disables iCloud delivery.

- The preview uses local calendar years and the club records still available. Books count separately on submission and completion. A read without a completion date stays out of annual totals.
- Meetings count once their scheduled time has passed or they are marked done, using the earlier date. This matches Schedule history and does not verify attendance.
- Polls count when created. Ratings count by their recorded date. Top read compares books completed that year using that year's ratings, breaking ties by rating count and then title.
- The shared edition freezes the owner's totals, monthly chart, club name and top read. It excludes member names, notes, meeting details, individual ballots and personal Shelf data.

Before a production release, verify the optional `BookClub.publishedWrapData` attribute in the SwiftData CloudKit schema and promote the development schema as needed. Also verify `mirrorKey` on `BookClub`, `BookSubmission`, `ClubMeeting`, `SelectionPoll` and `DiscussionPrompt`: it lets two devices of one person agree on which copy of a shared row to keep. Running a signed Debug build with `BOOKLOOM_PRIME_CLOUDKIT_SCHEMA=1` registers these fields in Development; the [CloudKit runbook](docs/cloudkit-sharing.md#production-checklist) covers deploying them. The shared-zone payload uses an optional field inside the existing owner snapshot. Verify delivery with two signed-in accounts running a Wrap-capable build.

## Develop

Requires Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
xcodegen generate
open BookLoom.xcodeproj
```

The project file is generated from `project.yml` and is git-ignored. Re-run `xcodegen generate` after editing `project.yml`.

## Test

```sh
# Full local unit-test gate (same platform bundles used by deploy.sh).
./scripts/test-native.sh
# Focused iteration; run the full applicable gate before shipping.
./scripts/test-native.sh --ios --only-testing BookLoomTests_iOS/SomeTestSuite
./scripts/test-native.sh --macos
# If needed, select an explicit available iPhone simulator by UDID.
./scripts/test-native.sh --ios --simulator-id YOUR_UDID
```

The script regenerates the project and uses checkout-local, platform-specific
DerivedData. It limits Xcode jobs and disables parallel XCTest workers.
Set `BOOKLOOM_TEST_SIMULATOR_ID=YOUR_UDID` to select an explicit simulator
for the local deployment test gate (or use the flag above for standalone tests).
When the optional slashdo native lane is installed, the script shares its
host-wide queue and simulator ownership/cleanup with other projects. It checks
the standard Codex, Claude and OpenCode slashdo locations, or use
`SLASHDO_NATIVE_XCODE=/path/to/native-xcode.sh`. An invalid explicit path fails
rather than bypassing the queue. Without slashdo, the script still works with
plain Xcode, runs serially, and warns that no host-wide lock is held; it does
not explicitly boot, shut down or erase devices. Xcode may leave a simulator
booted. Do not run several fallback native jobs concurrently.
Local deployment archives and exports also use this same optional lane, one
Xcode action at a time, without wrapping the whole deployment or nesting
locks. Archives use a checkout-local platform-specific DerivedData directory
under `.build/ArchiveDerivedData/` (reused across local deploys) and at most
three compiler jobs. The existing tests, signing
flags, entitlement checks, export and TestFlight upload steps remain required.
Without slashdo, archive/export remain available through direct Xcode with
the same uncoordinated-lane warning.

## Sample Data

Launch with deterministic in-memory screenshot data:

```sh
xcodebuild build -project BookLoom.xcodeproj -scheme BookLoom_macOS \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO
open .build/DerivedData/Build/Products/Debug/BookLoom.app --args -SeedSampleData
```

In Xcode, add `-SeedSampleData` to Run > Arguments. The sample launch includes a configured member, a shared test club, current read, proposals, completed history, ratings, notes, discussion prompts, meetings, RSVPs, a ranked poll, and two queued Goodreads imports in the Club → Imports segment.

The SwiftData store is in memory, but the pending Imports list is not: it is saved in the app's standard defaults. The unsigned build above runs outside the sandbox and doesn't share the installed app's defaults. A signed sample launch on a Mac, including one from Xcode, replaces the pending Imports list in the installed app.

## Screenshots

Regenerate iPhone and iPad App Store screenshots:

```sh
./take_screenshots.sh
```

Useful variants:

```sh
./take_screenshots.sh --iphone-only
./take_screenshots.sh --ipad-only
./take_screenshots.sh --screen 01_books
./take_screenshots_macos.sh
```

Captured screens (in order): `01_books`, `02_shelf`, `03_import`, `04_current_read`, `05_polls`, `06_vote`, `07_discussions`, `08_schedule`, `09_meeting`, `10_add_book`. Each maps to a `-screenshotRoute` value handled by `RootView.navigateToScreenshotRoute`. The Shelf screen uses seeded personal `LibraryBook` records, while the Import screen relies on two pre-seeded Goodreads pending imports (`ScreenshotSampleData.seedShelfImports`); to add or rename screens, update both `BookLoomUITests/ScreenshotTests.swift` and the route switch in `RootView.swift`.

Run the Dynamic Type stress test (largest accessibility text) with:

```sh
xcodebuild test -project BookLoom.xcodeproj -scheme BookLoom_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro Max' \
  -only-testing:BookLoomUITests_iOS/ScreenshotTests/testCaptureLargestDynamicType
```

Output lands in `screenshots/{locale}/{device}_a11y/` and uses the `-screenshotDynamicType accessibility5` launch arg to override `DynamicTypeSize`. Use this to verify layout adapts when users have set the largest text size in Accessibility → Display & Text Size.

Outputs are written to `screenshots/{locale}/{device}/`. Override simulator defaults with `BOOKLOOM_IPHONE_DEVICE`, `BOOKLOOM_IPHONE_OS`, `BOOKLOOM_IPAD_DEVICE`, and `BOOKLOOM_IPAD_OS`.

## Deploy to TestFlight

GitHub Actions only builds and tests — TestFlight uploads happen locally via `deploy.sh`.

1. Copy `.env.example` to `.env` and fill in your App Store Connect API key details (path to `.p8` file, key ID, issuer ID).
2. Make sure your distribution cert is in your keychain (run a one-time `Product → Archive` in Xcode if not).
3. Run:

```sh
./deploy.sh                # builds and uploads iOS + macOS
./deploy.sh --ios          # iOS only
./deploy.sh --macos        # macOS only
./deploy.sh --skip-tests   # skip test step
```

The script auto-bumps `CURRENT_PROJECT_VERSION` in `project.yml`, regenerates the Xcode project, archives and exports, verifies CloudKit and App Group entitlements in the exported iOS IPA signatures and provisioning profiles, and uploads via `altool`. Build number bump is rolled back automatically if any step fails, unless an upload already succeeded; then the new build number is kept.

## License

Personal project — no license granted.

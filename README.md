# Duplicate Cleaner for iOS

Native SwiftUI duplicate cleaner for iOS 17 and later. Processing is local. No subscriptions, accounts, analytics or third-party runtime libraries.

## Build on a Mac

Install Xcode, open it once and install an iOS simulator runtime. Install XcodeGen with Homebrew:

```bash
brew install xcodegen
git clone https://github.com/lxhako/delete-duplicate-ios-app.git
cd delete-duplicate-ios-app
xcodegen generate
open DuplicateCleaner.xcodeproj
```

Select the DuplicateCleaner scheme. For a physical iPhone, choose your Apple development team in Signing & Capabilities, connect the phone, enable Developer Mode if prompted and select your device. Use a unique bundle identifier if required. Press Run. Windows can edit and pull the repository, but cannot run Xcode or sign the app locally.

## Workflow

1. Grant full Photos access or scan a limited selection.
2. Choose a similarity level. iCloud original downloads are off by default.
3. Scan. Pause and cancel take effect between assets; the current original download/hash may finish first. Keep the app in the foreground.
4. Smart Select selects exact duplicates only and never automatically selects favorites. Every group has a protected keeper.
5. Open previews and review similar photos manually. Version 0.3.0 offers high-confidence Smart Select, exact-only selection and opt-in selection of all suggestions. All automatic modes exclude favorites and protected keepers. Users can change the keeper, which clears that group’s selection, and review selected copies before deleting. High-confidence matching uses a stricter RGB and hash threshold, not full pixel equality.
6. Review the selected count and estimated storage, then approve deletion and the iOS confirmation. Deleted assets normally go to Recently Deleted and iCloud Photos may sync the deletion to other devices.

## Implementation and limitations

- SHA-256 streams every original PhotoKit resource, including paired Live Photo resources. Assets with a failed resource are not eligible for exact matching. This is a conservative exact match, not a guarantee that library albums, captions or edits are identical.
- A 64-bit difference hash and aspect ratio check shortlist candidates. A 24 × 24 spatial RGB signature verifies global differences, local 4 × 4 regions and the fraction of strongly changed pixels. Strict/Normal/Relaxed use Hamming thresholds 3/5/8 plus progressively wider RGB limits. Every pair in a similar group must pass. Similar results are still suggestions and false positives or missed duplicates remain possible. Similar detection does not use Apple Vision yet.
- Videos support exact matching and frame previews only. Similar video detection and video playback previews are future work.
- Groups are disjoint, and similar groups exclude all exact-group members. This protects keepers but can miss additional similar copies.
- Keepers are ranked by favorite status, resolution, known original resource bytes and oldest creation date. Album membership and captions are not ranked.
- Cache stores asset identifiers, fingerprints and metadata in the local Caches directory. Version 0.2.0 reuses compatible cached exact hashes from 0.1.0 but regenerates missing color signatures. Changed assets are fingerprinted again; items with missing modification dates are not reused. Interrupted scans reuse saved fingerprints on the next scan, but there is no background execution or exact scan-position restoration.
- Scanning streams resources sequentially to limit memory; a large library may take considerable time. No guarantees about estimated storage recovery, iCloud availability or processing speed.
- A full scan is required after deletion. Changed/disappeared assets or keepers block deletion. Back up important photos and test against a small library before running on your primary collection.

## Test

```bash
xcodegen generate
xcodebuild -scheme DuplicateCleaner -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Use Xcode's Product > Test with an installed simulator for the matcher unit tests. Physical-device permission, scan and deletion behavior must be tested separately.

## Version information

Tap the information button in the navigation bar to see the installed marketing version and build number from the application bundle. Version 0.3.0 keeps the existing fingerprint cache format.

## Version 0.4.0

Video matching compares seven sampled frames, aspect ratio and duration; it does not compare audio or all frames. Similar videos are excluded from automatic selection and must be reviewed and manually selected. Video previews use locally available media. Settings include scan scope, similarity, appearance, sorting and cache clearing. Storage is volume capacity and available capacity, with original-resource size estimates and immediate free-space change (not guaranteed attributable to deletion). Scoped scans preserve other cached assets.

## Version 0.5.0

Bulk selection now includes similar videos, with optional favorite protection and mandatory keeper protection. Adaptive video sampling (7/13/25 frames), saved results, persisted scan options, optional completion notifications, limited iOS background task grace period, cache checkpointing and cleanup totals. German localization is partial; English fallback. Background execution may be suspended; restart scan to reuse fingerprints. Audio matching is not implemented.

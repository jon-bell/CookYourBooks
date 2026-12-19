# CookYourBooks for Apple Platforms (iOS 17+ & macOS 14+)

Native Swift 6 + SwiftUI multiplatform app backed by `Packages/CookYourBooksKit` (GRDB.swift WAL SQLite, FTS5 + SIMD vector semantic search, and columnar MessagePack Supabase sync).

## Architecture

- **`Packages/CookYourBooksKit`** (SwiftPM, builds & tests on Linux, iOS, and macOS):
  - `CookYourBooksDomain` — Pure Swift value types (`Recipe`, `Ingredient`, `Quantity`, `Instruction`, `Servings`, `RecipeCollection`, `CookingEvent`, `RecipeTag`, `CollectionNote`), layered `ConversionRegistry`, `ShoppingList`, `RecipeTextParser`, `NutritionMath`, `RecipeLinks`, `MarkdownExporter`, `EmbeddingModel`, and wire-compatible `RecipeJSONCodec`.
  - `CookYourBooksData` — Native SQLite via **GRDB.swift `DatabasePool` (WAL mode)** with concurrent multi-reader pool, per-account isolated database files, covering partial indexes, native **FTS5** full-text index (`recipes_fts`), batched sync upserts, atomic outbox + hard-delete tombstones, and live `ValueObservation` streams.
  - `CookYourBooksSearch` — Hybrid FTS5 + SIMD cosine vector search (`Accelerate`/`cblas_sgemv` on Apple Silicon, `SIMD4` fallback on Linux) with `gte-small` adaptive floor calibration.
  - `CookYourBooksSync` — Zero-dependency MessagePack columnar snapshot decoder (`library-snapshot` 2-stage progressive `meta` → `bodies`), composite `(updated_at, id)` keyset incremental pull, FIFO outbox pusher (`save_recipes_graph` 25-item batching), and Supabase Auth/PostgREST/RPC/Edge Function client.
- **`apps/apple`** — Native multiplatform SwiftUI shell (`NavigationSplitView` + keyboard shortcuts on macOS, `TabView` on iOS, native Share Extension, Sign in with Apple, Keychain session storage).

## Building & Testing

### Core Package (Linux or macOS)

```bash
cd Packages/CookYourBooksKit
swift test --configuration release
```

### Xcode Multiplatform Project (macOS)

Use Xcode 16.3 or later for local builds. iOS archives sent to App Store Connect require the iOS 26 SDK or later.

```bash
brew install xcodegen
cd apps/apple
xcodegen generate
open CookYourBooks.xcodeproj
```

Or build from CLI:

```bash
# macOS
xcodebuild -project CookYourBooks.xcodeproj -scheme CookYourBooks -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

# iOS Simulator
xcodebuild -project CookYourBooks.xcodeproj -scheme CookYourBooks -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

## Release pipeline (TestFlight & App Store)

The native app replaces the legacy Capacitor shell (`apps/mobile/ios`) on the
**same App Store record**: bundle IDs `app.cookyourbooks` /
`app.cookyourbooks.ShareExtension`, team `YNDYJ3A9CQ`, and signing material
from the private `jon-bell/cookyourbooks-certs` repo via `fastlane match`.

### Checked-in vs generated

| Path | Status |
| --- | --- |
| `project.yml` | checked in — the single source of truth |
| `Resources/Assets.xcassets` | checked in — `AppIcon` (iOS single-size 1024 + full macOS size set) |
| `Resources/PrivacyInfo.xcprivacy` | checked in — privacy nutrition metadata + required-reason APIs (`UserDefaults` `CA92.1`, `FileTimestamp` `C617.1`) |
| `Resources/CookYourBooks-iOS.entitlements` | checked in — Sign in with Apple, Associated Domains (`applinks:cookyourbooks.app`), and app group |
| `Resources/CookYourBooks-macOS.entitlements` | checked in — the same plus App Sandbox, outgoing network, user-selected files |
| `ShareExtension/ShareToCookYourBooks.entitlements` | checked in — app group only |
| `CookYourBooks.xcodeproj`, `Resources/Info.plist`, `ShareExtension/Info.plist` | **generated** by `xcodegen generate` — never commit |
| `build/`, `vendor/`, `fastlane/.env` | local output / secrets — never commit |

Entitlements are wired through SDK-conditional `CODE_SIGN_ENTITLEMENTS` build
settings, not XcodeGen's `entitlements:` block, because that block writes a
single file for every platform — and macOS sandbox keys in the iOS
entitlements fail App Store signing validation.

Signing: Debug uses automatic signing everywhere. Release uses manual signing
with `Apple Distribution` + the `match AppStore …` profiles **for `iphoneos`
only** (macOS Release keeps automatic signing).

### Supabase config

`AppModel.defaultSupabaseConfig()` reads `SUPABASE_URL` / `SUPABASE_ANON_KEY`
from the process environment first (handy in an Xcode scheme), then from
`Info.plist`, then falls back to the local stack (`http://127.0.0.1:54421`).
Set both values together when overriding the backend.

For shipped builds, `fastlane generate_project` runs `xcodegen generate` and
then writes the two values **verbatim** into the generated
`Resources/Info.plist` with `PlistBuddy`. That deliberately avoids `.xcconfig`
files, where `//` starts a comment and `https://x.supabase.co` silently
becomes `https:`. `beta` and `release` require an HTTPS hosted endpoint and a
publishable key or legacy anon JWT. `VITE_SUPABASE_URL` and
`VITE_SUPABASE_ANON_KEY` are accepted as fallbacks.

The app accepts `cookyourbooks://share` and `cookyourbooks://household/join`.
It also handles `https://cookyourbooks.app/share` and
`https://cookyourbooks.app/household/join` when delivered to it. Automatic
opening from Safari requires a matching website association file and the
Associated Domains capability on the signing profiles.

### Fastlane

```bash
cd apps/apple
bundle config set --local path vendor/bundle
bundle install                      # fastlane 2.234.0 + fastlane-plugin-sentry
cp fastlane/.env.example fastlane/.env   # fill in ASC key, MATCH_PASSWORD, Supabase

bundle exec fastlane generate_project    # xcodegen + Info.plist Supabase patch
bundle exec fastlane certs               # pull match profiles (read-only)
bundle exec fastlane beta                # build + TestFlight ("Friends & Family")
bundle exec fastlane release             # build, upload, and submit for App Store review
bundle exec fastlane upload_dsyms        # re-upload dSYMs to Sentry
```

`beta` signs and exports the iOS archive with a build number at least as
high as the commit count and higher than the latest upload for that app
version. The project, app, and Share Extension use the same build number.
The lane verifies the exported IPA, attempts the Sentry symbol upload,
uploads with Pilot, and waits for that version and build to finish processing
before distributing it to the external group.

`release` uses the same archive and upload steps, sets the App Store
version to manual release, and submits the processed build by version and
build number.

### CI

`.github/workflows/mobile.yml` provides these iOS jobs:

- **Push to `main`** touching the native app, Kit, or mobile workflow runs
  `fastlane beta` on `cyb-mac`.
- **`workflow_dispatch`** supports `ios` on a GitHub-hosted runner and
  `ios-beta` or `ios-release` from `main` on `cyb-mac`.
- **`ios-screenshots`** is a manual job on `main` that captures the native
  SwiftUI app (`apps/apple`) on iPhone 6.9" and iPad 13" simulators using
  `scripts/ios-screenshots/capture.mjs` (`CYB_SCREENSHOT_MODE` build) and can
  optionally load the demo library (`cyb demo load`) and upload screenshots to
  App Store Connect.

`.github/workflows/swift.yml` runs the package tests (Linux + macOS) and the
unsigned macOS and iOS Simulator builds on GitHub-hosted runners, including
for pull requests.

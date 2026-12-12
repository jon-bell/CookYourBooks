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
| `Resources/CookYourBooks-iOS.entitlements` | checked in — Sign in with Apple + app group **only** (what the match AppStore profile authorizes) |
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

For shipped builds, `fastlane generate_project` runs `xcodegen generate` and
then writes the two values **verbatim** into the generated
`Resources/Info.plist` with `PlistBuddy`. That deliberately avoids `.xcconfig`
files, where `//` starts a comment and `https://x.supabase.co` silently
becomes `https:`. `beta` / `release` refuse to run if either value is missing,
the URL isn't `https://`, or it points at localhost — so an IPA can never ship
pointing at a dev stack. `VITE_SUPABASE_URL` / `VITE_SUPABASE_ANON_KEY` are
accepted as fallbacks.

### Fastlane

```bash
cd apps/apple
bundle config set --local path vendor/bundle
bundle install                      # fastlane 2.234.0 + fastlane-plugin-sentry
cp fastlane/.env.example fastlane/.env   # fill in ASC key, MATCH_PASSWORD, Supabase

bundle exec fastlane generate_project    # xcodegen + Info.plist Supabase patch
bundle exec fastlane certs               # pull match profiles (read-only)
bundle exec fastlane beta                # build + TestFlight ("Friends & Family")
bundle exec fastlane release             # beta + submit for App Store review
bundle exec fastlane upload_dsyms        # re-upload dSYMs to Sentry
```

`beta`: validate Supabase config → `certs` + keychain partition list →
`generate_project` → `bump_build` (`CURRENT_PROJECT_VERSION` = `git rev-list
--count HEAD` on the project and every target) → `gym` (iOS-only archive of
the multiplatform scheme) → Sentry dSYMs → two-pass `pilot` (upload, then
`distribute_only` to the external group, superseding any build still waiting
for review).

### CI

`.github/workflows/mobile.yml` (`ios` job, `cyb-mac` runner):

- **PRs** touching `apps/apple/**` / `Packages/CookYourBooksKit/**`: unsigned
  iOS Simulator build.
- **Push to `main`** touching those paths: `fastlane beta` → TestFlight.
- **`workflow_dispatch`**: `ios` (simulator build) or `ios-release`
  (`fastlane release`).

`.github/workflows/swift.yml` runs the package tests (Linux + macOS) and the
unsigned macOS + iOS Simulator builds.

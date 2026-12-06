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

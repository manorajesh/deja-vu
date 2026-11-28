# FORK.md

`déjà-vu` is a fork of [Maccy](https://github.com/p0deje/Maccy) by Alexey Rodionov,
used under the MIT licence. This file is the cherry-pick checklist: every upstream
file we modify, and why. When picking an upstream commit, consult this list first —
anything touching a file below needs a look, anything else should apply cleanly.

## Policy

- Upstream directory structure and filenames stay byte-identical wherever unmodified.
  The source directory is still `Maccy/`, the project is still `Maccy.xcodeproj`, and
  the app entry point is still `MaccyApp`. Renaming those would guarantee a conflict in
  every upstream file forever, for cosmetics nobody sees.
- Type names and internal identifiers are kept (`History`, `HistoryItem`, `Clipboard`,
  `AppState`, `fromMaccy`, `copyInMaccy`). Only *values* that must be ours change.
- All new work lives in new directories, which can never conflict.
- Diacritics (`déjà-vu`) appear only in display strings, docs and assets. Everything
  touching the filesystem, build system, codesigning or shell is ASCII (`DejaVu`).

## Upstream remote

```
git remote add upstream https://github.com/p0deje/Maccy.git
git fetch upstream
git cherry-pick <sha>          # pick specific fixes; never merge releases wholesale
```

Forked at upstream `39e0ba5` (Maccy 2.7.1).

## New directories (no upstream counterpart, never conflict)

| Path | Contents |
|---|---|
| `DejaVuCore/` | Local Swift package: the archive store, embedding pipeline, graph layout, import/export. Unit-testable from the command line without Xcode. |
| `Maccy/Graph/` | The map window: model, canvas, timeline, window controller. |
| `Maccy/Maintenance/` | Background embedding/layout/tiering, plus DEBUG-only demo data and automation. |
| `scripts/` | `render-icon.swift` (regenerates every icon size), `pbx-add.py` (registers a new source with the project), `dv-debug.swift` / `dv-shot.swift` (drive and screenshot a testing instance). |

## Modified upstream files

### Build system and branding — expect a conflict on every pick; resolve in seconds

| File | Change |
|---|---|
| `Maccy.xcodeproj/project.pbxproj` | App target and product renamed `Maccy` → `DejaVu`; bundle IDs → `com.mano.dejavu{,.tests,.uitests}`; `TEST_HOST` path follows the product rename. |
| `Maccy.xcodeproj/xcshareddata/xcschemes/DejaVu.xcscheme` | Renamed from `Maccy.xcscheme`; buildable/blueprint names follow the target rename. |
| `Maccy.xctestplan` | `targetForVariableExpansion` name follows the target rename. |
| `Maccy/Info.plist` | `CFBundleDisplayName` = `déjà-vu`; copyright retains MIT attribution; `SUFeedURL` → this repo. |
| `appcast.xml` | Reset to an empty channel for this repo. Take upstream's release notes never — regenerate on our own releases. |
| `.periphery.yml` | Scheme and target names follow the rename. |
| `.github/ISSUE_TEMPLATE/*.yml` | Product name, FAQ link, `defaults` domain. |
| `Maccy/**/*.lproj/*.strings` (81 files) | `org.p0deje.Maccy` → `com.mano.dejavu` (the `defaults` domain, which appears in the "turn off" shell snippets), and the product name → `déjà-vu`. |

### Source files

| File | Change | Why |
|---|---|---|
| `Maccy/About.swift` | Rewritten. | Links point at this fork; retains the required MIT attribution to Maccy. Upstream's personal credits are not ours to display. |
| `Maccy/AppDelegate.swift` | Fallback bundle ID literal. | Used when `Bundle.main.bundleIdentifier` is nil. |
| `Maccy/Extensions/Defaults.Keys+Names.swift` | Fallback bundle ID literal. | Same. |
| `Maccy/Extensions/NSPasteboard.PasteboardType+Types.swift` | `fromMaccy` raw value → `com.mano.dejavu`. | **Load-bearing, not cosmetic.** This marker is how the app recognises its own copies. If it stayed `org.p0deje.Maccy`, a side-by-side Maccy and déjà-vu would each treat the other's pastes as their own and stop recording them. The *symbol* name is deliberately unchanged. |
| `Maccy/Observables/History.swift` | Logger label; every persistence call now targets the archive; `limitHistorySize` demotes instead of deleting; dedupe goes through the content hash; the item is persisted *after* the duplicate merge rather than before. | The fork's central behavioural change. Exceeding the popup's size is no longer a reason to lose a clip. |
| `Maccy/Models/HistoryItem.swift` | No longer a SwiftData `@Model`: a plain `@Observable` class with hand-written identity equality, an `archiveID`, a `contentHash`, and lazily-loaded `contents`. | The `@Model` macro supplied observation, identity and faulting; all three had to be replaced by hand. Contents load on demand so opening the popup does not decrypt every image in the window. |
| `Maccy/Models/HistoryItemContent.swift` | No longer a `@Model`; identity `Hashable`. | Same. |
| `Maccy/Clipboard.swift` | Removed the macOS 14 early `insertIntoStorage` call. | **The one capture-layer edit.** It was a SwiftData workaround that ran *before* the item's title and source application were set, relying on the context to track later mutations. The archive has no such tracking, so it would have persisted a blank row. Persistence now happens once, in `History.add`, after the item is complete. Everything else in the capture layer is untouched. |
| `Maccy/Views/ContentView.swift`, `Maccy/Observables/AppState.swift` | Dropped `.modelContainer(...)`; AppState gained `openGraph()` and the Archive settings pane. | No SwiftData container to inject. |
| `Maccy/AppDelegate.swift` | Opens `Storage.shared` explicitly at launch, and starts `MaintenanceCoordinator`. | Opening the archive touches the Keychain, which can block indefinitely on an authorization prompt or a locked keychain. Left lazy, that happened inside a SwiftUI body evaluation and hung the app with no output — observed, not theorised. At launch it is merely a slow start. |
| `Maccy/Observables/Footer.swift` | Added the Graph entry. | |
| `Maccy/Settings/PinsSettingsPane.swift` | `@Query` replaced with a filter over the live history; selection keyed by the item's own id. | Pinned clips are always resident, so there is nothing to fetch. |
| `Maccy/Observables/SlideoutController.swift` | Logger label. | |
| `Maccy/Storage.swift` | Support-directory path `Maccy/` → `DejaVu/`. Replaced entirely in phase 1. | |
| `Maccy/Views/ListHeaderView.swift` | Title literal → `Text(verbatim: "déjà-vu")`. | Not a localisation key upstream either. |
| `Maccy/Intents/{Clear,Delete,Get,Select}.swift` | `IntentDescription` product name. | User-visible in Shortcuts. |
| `Maccy/Extensions/KeyboardShortcuts.Name+Shortcuts.swift` | Default popup hotkey ⇧⌘C → ⌃⌘V. | Two apps registering the same global hotkey means only one ever opens; déjà-vu is meant to run beside Maccy. Every locale's `GeneralSettings.strings` tooltip follows. |
| `Maccy/MenuIcon.swift` | `.maccy` now returns the drawn `MenuBarEcho` icon. | The raw value is kept so existing preferences still resolve. |
| `Maccy/Settings/AppearanceSettingsPane.swift` | `contentWidth` 650 → 450. | At 650 the pane overflowed the settings window and its labels were clipped on the left. Worth offering upstream. |
| `Maccy/Views/ListHeaderView.swift` | Title drawn in the app's gradient. | The one splash of brand colour in the popup. |
| `Maccy/Clipboard.swift` (DEBUG only) | Private pasteboard under XCTest, or with `enable-testing -DejaVuPasteboard <name>`; synthetic paste disabled when it is in use. | Tests and hand-testing no longer overwrite the real clipboard or feed other clipboard managers. Compiles out of release builds. |
| `MaccyTests/*.swift` | `@testable import Maccy` → `DejaVu`; `Storage.shared.context` calls removed; storage assertions rewritten against the archive; `testMaxSize` now asserts demotion rather than deletion. | Follows the module rename and the storage swap. |

Comments citing upstream issue URLs (`github.com/p0deje/Maccy/issues/...`) are left
untouched everywhere — they are accurate citations and touching them only creates conflicts.

## Known deviations to re-check on every upstream pick

- Anything upstream does to `Storage.swift`, `History.swift`, `HistoryItem.swift` or
  `HistoryItemContent.swift` lands in code we have restructured. Read the upstream diff
  for intent, then port the intent by hand.
- Upstream changes to `Clipboard.swift` should apply cleanly: the capture layer is
  deliberately unmodified.

## Local builds and the Keychain

The archive key lives in the Keychain. With a provisioned signing identity the app uses the
data-protection keychain, which binds the item to the code signature. A locally-built copy
has no such identity, every data-protection call returns `errSecMissingEntitlement`, and the
app falls back to the legacy file keychain — which is weaker, and which the Archive settings
pane says so out loud.

The consequence to know about while developing: **an ad-hoc signature changes on every
rebuild**, so the legacy keychain stops recognising the app as the one that stored the key
and puts up an authorization dialog. Click "Always Allow", or reset:

```sh
security delete-generic-password -s com.mano.dejavu.archive -a archive-main
security delete-generic-password -s com.mano.dejavu.archive -a archive-blobs
rm -f ~/Library/Containers/com.mano.dejavu/Data/Library/Application\ Support/DejaVu/*.sqlite*
```

Creating a key never prompts, so a fresh archive always starts cleanly.

Two bugs in this area are worth remembering, because both were found by running the app
rather than by testing it:

1. The Keychain read originally consulted only the data-protection keychain. Querying it
   without the entitlement returns `errSecItemNotFound` — not a permission error — so the
   app concluded no key existed, minted a new one, and left the previous archive
   permanently undecryptable. On every launch. `ArchiveStore` now refuses to open an
   existing database alongside a freshly-minted key.
2. The archive was opened lazily from `ContentView.body`, so the Keychain prompt blocked
   the main thread mid-render and the app hung silently.

## Known-failing upstream tests

`ClipboardTests.testIgnoreApplication` and `testIgnoreAllApplicationsExcept` hard-code
`com.apple.dt.Xcode` and `com.apple.finder` as the frontmost application, so they pass only
when run from Xcode or on upstream's CI. Under `xcodebuild` from a terminal the frontmost
app is the terminal, and both fail. This is inherited from upstream and unrelated to the
fork; measured on this machine the frontmost bundle id during a test run is
`com.mitchellh.ghostty`.

## Building and signing locally

Sign with your Apple Development certificate. A stable identity means the Keychain and
the Accessibility permission recognise every rebuild as the same app, so neither asks
again:

```sh
xcodebuild -project Maccy.xcodeproj -scheme DejaVu -configuration Debug \
  -destination 'platform=macOS' build \
  CODE_SIGN_IDENTITY="Apple Development" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=48Y89F7LDM
```

Ad-hoc signing (`CODE_SIGN_IDENTITY="-"`) also works, but its signature changes on every
build, so the legacy Keychain prompts after each rebuild.

`CODE_SIGNING_ALLOWED=NO` builds and runs, and is quietly wrong: the binary ends up
`linker-signed` with no entitlements, so the App Sandbox does not apply and the archive is
written to `~/Library/Application Support/DejaVu` rather than into the container. Check with
`codesign -d --entitlements - <path>.app` — `com.apple.security.app-sandbox` must be listed.
Running the executable directly from a shell has the same effect for a different reason, so
launch the `.app` when verifying anything about paths or sandboxing.

## Exercising the app by hand without touching your real data

```sh
open -n DejaVu.app --args enable-testing -DejaVuSeedDemo YES -DejaVuPasteboard com.mano.dejavu.testing
swift scripts/dv-debug.swift openGraph        # or search:<text>, mode:time, select:match, openSettings:archive …
swift scripts/dv-shot.swift /tmp/dejavu       # PNGs of déjà-vu's own windows only
```

`enable-testing` uses a throwaway archive with an in-memory key and separate preferences;
`-DejaVuPasteboard` keeps it off the real clipboard; `-DejaVuSeedCount 6000` makes a large
archive for performance work (draw times land in the container's `tmp/dejavu-frames.log`).

## Adding new files

`Maccy.xcodeproj` lists its sources explicitly — there are no file-system synchronized
groups. A new `.swift` file that is not registered in `project.pbxproj` compiles into
nothing and fails silently, which for a test file looks like the tests simply not running.

## Deviations from the plan, and why

- **SQLCipher directly, not GRDB.** GRDB with SQLCipher over SPM requires editing GRDB's own
  `Package.swift` to uncomment its SQLCipher target — that is, maintaining a fork of GRDB.
  Every reason the plan gave for choosing GRDB (encryption, FTS5, aggregates, vector maths)
  is a SQLite capability rather than a GRDB one, so `DejaVuCore/Sources/DejaVuCore/SQLite`
  is a focused layer over SQLCipher's official xcframework instead: connection, statement,
  serial queue, migrator. It also gives direct control over the pragmas phases 1 and 7
  depend on — `key`, `secure_delete`, `wal_checkpoint(TRUNCATE)`, `incremental_vacuum`, and
  `ATTACH ... KEY` for the blob database.
- **LZFSE, not zstd.** Apple's Compression framework has no zstd, and vendoring a codec that
  must stay correct forever to gain a few percent over a hardware-tuned one is a poor trade.
  LZFSE is competitive on the markup blobs that actually matter and decodes faster.
- **`clip_projection` is a view, not a materialised table.** It is a three-way join on
  indexed integer primary keys, which SQLite serves in milliseconds at the scale in
  question, and a view cannot drift out of sync with its sources. Materialise it if
  profiling ever demands it.

## Embeddings: what runs, and why

- **Text: Apple's `NLEmbedding.sentenceEmbedding(for: .english)`** (512-d, on-device,
  ships with macOS). Chosen by measurement on clipboard-shaped pairs: mean
  related-vs-unrelated cosine margin 0.44, against 0.20 for mean-pooled
  `NLContextualEmbedding` (whose vectors all sit in a narrow cone) and ~0 for the hashing
  placeholder on text sharing no words. Mixing the hashing vector in as a lexical component
  lowered the margin at every weight tried. macOS 27's FoundationModels has language models
  but no embedding API, so this is the newest on-device option. `HashingEmbedder` remains
  as the fallback and for deterministic tests.
- **Images: Vision `VNGenerateImageFeaturePrintRequest`** (768-d), a second, separately
  weighted edge source. Floor 0.72: related photos score 0.8–0.97, while any two
  screenshots of text score ~0.6 whatever they say — their meaning reaches the map through
  OCR instead.
- **Clips with no vector** (UUIDs, hashes, unrepresentable text) are tied to the clips
  copied around them, so every clip is on the map.
- A model change re-queues stale vectors and rebuilds the map from scratch on next launch.
- **Known weakness:** the sentence model clusters whole clips well but ranks *short
  queries* noisily — a few generic sentences score high against almost anything (hubness;
  mean-centering helped only marginally). The map's search therefore leads with exact
  words and adds only strongly similar clips. A stronger model (Qwen3-Embedding-0.6B,
  Apache 2.0, via Core ML) would fix this; it is a drop-in `TextEmbedder`.

## Not yet done

- **No Matryoshka vector tiering by age.** It needs a Matryoshka-trained model; Apple's
  sentence model is not one, so truncating its vectors would just degrade them. Revisit
  with a model swap.
- **New strings are translated into the major locales only** (see the commit that added
  them); every other locale falls back to English.
- **The first launch of a build with a new signing identity asks for Keychain access once.**
  Sign with the same Apple Development identity every time (see "Building and signing
  locally") and it never asks again.

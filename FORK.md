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
| `Maccy/Observables/History.swift` | Logger label. Plus the archive seam (phase 1+). | See below. |
| `Maccy/Observables/SlideoutController.swift` | Logger label. | |
| `Maccy/Storage.swift` | Support-directory path `Maccy/` → `DejaVu/`. Replaced entirely in phase 1. | |
| `Maccy/Views/ListHeaderView.swift` | Title literal → `Text(verbatim: "déjà-vu")`. | Not a localisation key upstream either. |
| `Maccy/Intents/{Clear,Delete,Get,Select}.swift` | `IntentDescription` product name. | User-visible in Shortcuts. |
| `MaccyTests/*.swift` | `@testable import Maccy` → `DejaVu`. | Follows the module rename. Mechanical; re-apply with sed after a pick. |

Comments citing upstream issue URLs (`github.com/p0deje/Maccy/issues/...`) are left
untouched everywhere — they are accurate citations and touching them only creates conflicts.

## Known deviations to re-check on every upstream pick

- Anything upstream does to `Storage.swift`, `History.swift`, `HistoryItem.swift` or
  `HistoryItemContent.swift` lands in code we have restructured. Read the upstream diff
  for intent, then port the intent by hand.
- Upstream changes to `Clipboard.swift` should apply cleanly: the capture layer is
  deliberately unmodified.

## Not yet done

- App icon and status-bar image are still upstream's artwork. They must be replaced
  before any public release.

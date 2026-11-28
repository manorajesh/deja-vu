# déjà-vu

A clipboard manager for macOS with a permanent, encrypted archive and a graph view
where spatial position encodes content similarity.

déjà-vu is a fork of [Maccy](https://github.com/p0deje/Maccy) by Alexey Rodionov.
Maccy's behaviour is preserved as-is — the popup, the capture layer, the keyboard-first
search. Everything déjà-vu adds is *additive*: a second storage tier, an embedding
pipeline, and a second window. It installs alongside Maccy with its own bundle ID and
its own container, so you can run both.

Requires macOS Sonoma 14 or higher; Liquid Glass on macOS 26 and later. Open it with
⌃⌘V — deliberately not Maccy's ⇧⌘C, so the two can run side by side.

## What it adds

- **A permanent archive.** Maccy trims history to a fixed size. déjà-vu keeps a hot ring
  buffer for the popup — unchanged behaviour — and moves everything else into an archive
  that grows unbounded, normalised and tiered on the way in.
- **Encryption at rest.** SQLCipher, with the key in the Keychain bound to the app's code
  signature. See [Threat model](#threat-model) for what that does and does not buy you.
- **A map of everything you have copied.** A second window (⌘G from the popup): a plain
  node-and-link graph where every clip is a dot, placed by what it says — embedded
  on-device with Apple's sentence model, images by Vision feature prints — and linked to
  its nearest neighbours, so a screenshot of an error sits next to the text of that error.
  Point at a clip to light it and its links. Switch to **Time** and the same clips spiral
  outward from today by session. Search *highlights* rather than filters, so the spatial
  context survives the query, and a timeline of your copying doubles as a date-range
  control. Standard toolbar, inspector and system colours, in light or dark mode.
- **Secure delete that means something.** Every clip's content is encrypted under its own
  key. Deleting a clip destroys that key, which makes the ciphertext unrecoverable
  wherever it still exists — freed pages, the WAL, the blob store, old backups.
- **Plaintext export**, round-trippable through the import wizard, so your history is
  never trapped in this app.

## Status

Under active development. See [FORK.md](./FORK.md) for the relationship to upstream and
the cherry-pick checklist.

## Install

No binary releases yet. Build from source with Xcode 26 or newer:

```sh
git clone https://github.com/manorajesh/deja-vu.git
cd deja-vu
xcodebuild -project Maccy.xcodeproj -scheme DejaVu -configuration Debug \
  -destination 'platform=macOS' build \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES
```

The signing arguments matter. Without an identity the build fails outright, and with
`CODE_SIGNING_ALLOWED=NO` the binary gets a bare linker signature carrying no entitlements —
which means no App Sandbox, and the archive lands in `~/Library/Application Support/DejaVu`
instead of the app's container. Verify with `codesign -d --entitlements - <path>.app`; it
should list `com.apple.security.app-sandbox`.

The Xcode project and source directory are still named `Maccy` on purpose — see
[FORK.md](./FORK.md#policy).

## Building locally

The archive key lives in the Keychain. A locally built copy is ad-hoc signed, and an ad-hoc
signature changes on every rebuild, so macOS will ask for Keychain permission each time you
rebuild. Click "Always Allow", or reset the key and start a fresh archive — see
[FORK.md](./FORK.md#local-builds-and-the-keychain).

## Importing from Maccy

déjà-vu is sandboxed and cannot read Maccy's container directly. Quit Maccy first so it
checkpoints its WAL, copy `Storage.sqlite`, `Storage.sqlite-wal` and `Storage.sqlite-shm`
out of `~/Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/`
into a normal folder, then point the import wizard at it. All three files matter — your
most recent clips live in the WAL.

## Threat model

With FileVault on, encrypting the database buys you protection against Time Machine
backups, cloud sync, and other processes running as your user. It does **not** protect a
running process's memory, and it is not a defence against someone who has your unlocked
machine.

Secure delete is crypto-shredding. Overwrite-in-place does not work on APFS —
copy-on-write means the old bytes cannot reliably be scribbled over, and local snapshots
may retain them regardless. Destroying a 32-byte key is a guarantee that scrubbing pages
is not. Out of reach, and documented in-app as such: APFS local snapshots, Time Machine
backups taken before the delete, the OS pasteboard itself, and this app's own memory
until it relaunches.

## Advanced

The `defaults` domain is `com.mano.dejavu`:

```sh
defaults write com.mano.dejavu ignoreEvents true   # stop recording
defaults write com.mano.dejavu ignoreEvents false  # resume
defaults write com.mano.dejavu clipboardCheckInterval 0.1
```

Everything documented in [Maccy's README](https://github.com/p0deje/Maccy#advanced)
applies, substituting that domain.

## Credit

déjà-vu exists because Maccy is a good, small, fast program that solves the capture
problem correctly. Everything below the archive layer is Alexey Rodionov's work, and the
translations are the work of Maccy's many contributors.

## License

[MIT](./LICENSE), inherited from Maccy.

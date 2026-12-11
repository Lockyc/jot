---
type: architecture
links:
  - rel: covers
    to: Sources
  - rel: see-also
    to: README.md
    note: human-facing counterpart — what jot is and how to build it
  - rel: see-also
    to: docs/FOLLOWUPS.md
    note: deferred work — what is next
---

# jot — agent notes

Hotkey-toggled macOS scratchpad: a menu-bar app with a floating panel holding seven plain-text
notes. Swift package, AppKit, one dependency, Sparkle (self-update), macOS 14+. What's next:
[docs/FOLLOWUPS.md](docs/FOLLOWUPS.md).

## Layout

- `Sources/JotCore/` — Foundation/CoreGraphics only: text transforms, line operations,
  multi-caret composition (`MultiEdit`, `Carets`), fuzzy match, the hotkey toggle rule, the
  panel's show/hide/tab/command decisions (`PanelSession`), panel placement, persistence. Keep AppKit out of it, so its rules stay unit-testable.
- `Sources/Jot/` — the AppKit executable. `JotController` owns the panel, store, hotkey and
  tabs, and carries out `PanelSession`'s effects without deciding anything; `Commands.swift` is
  the command registry.
- `Tests/JotCoreTests/` — XCTest examples, plus Swift Testing property tests (`PropertyBased`,
  test-only) over the multi-caret ops and a model test of `PanelSession` over a real
  `NoteStore`; `swift test`.
- `Tests/JotTests/` — the AppKit views and `JotController.build()`, never shown: every case
  extends `OffscreenTestCase`, whose tearDown fails on a visible window or an active app.
- `Support/Info.plist` — bundle template; `just bundle` stamps `VERSION` into it.
- `Support/icon.svg` — the app icon master; `just icons` renders `AppIcon.icns` and `icon.png` from it.

## Invariants

- **The toggle decision is `ToggleRule.action(panelVisible:appActive:)`, nothing else.** Never
  add selection, first responder or sheet state as an input — that is the bug jot replaces Tot
  over. Anything that would open a window over the panel (the ⌘K palette) is an overlay inside
  it instead, so the panel stays key.
- **`Commands.swift` is the single source for every action's title, shortcut and availability.**
  The key monitor, palette, toolbar buttons and status menu all read it; a new action is one
  registry entry and nothing else. Whether a key reaches the registry at all (editor focused, no
  IME composition, palette not focused) is `KeyRouting.route`. Editing keys are the exception —
  `EditorView`'s overrides of Tab/⇧Tab, ↩, ⌫ and ⌘←, plus the per-caret text commands in
  `EditorView+Carets.swift` — and the registry carries only Tab/⇧Tab, as a `hint`.
- **Every jot edit goes through `EditorView.apply(_: MultiEdit)`**, built by
  `MultiEdit.perSelection` over `EditorView.selections`; one caret's typing stays native.
  Never read `layoutManager` or override `draw(_:)`: either silently drops the editor from
  TextKit 2 to TextKit 1 (`configurePlain` asserts it in debug builds).
- Notes are plain files the user greps and edits: `~/Documents/jot/1.txt`…`7.txt` plus
  `state.json`. No sync of any kind.
- The README's shortcut table is `Jot --print-shortcuts` (`Command.shortcutTable`) pasted in;
  `just gate` fails when they differ.

## Build, test, verify, branches

- `just test`, `just gate`; `just run` builds and launches `build/jot.app` with `--background`:
  menu bar only, no focus taken, the panel waits for the hotkey.
- Verify UI changes in the running app. Quit Tot first if it is
  running (`pkill -x Tot`): it holds ⌃⇧T too. A locked screen (front app `loginwindow`) swallows
  synthetic keys — check `lsappinfo front` before driving.
- Every release reads `docs/release-queue.md` first and runs each entry it makes due.
- Branches: `main` + `dev`. Work lands on `dev`; a release fast-forwards `main` from `dev`
  (`git merge --ff-only dev`). Docs-only changes may land on `main` and are forward-merged into
  `dev` immediately.
- Version: the root `VERSION` file is the only source; a release tags `v<VERSION>` and publishes
  a GitHub release with notes, `jot.zip` and the Sparkle `appcast.xml` the app's `SUFeedURL`
  reads. The release interface: `just gate`, `VERSION`, `just bundle` (signs with
  `APPLE_SIGNING_IDENTITY`, else the keychain's Developer ID, else ad-hoc), `info_plist`, `just sparkle-bin`.

# ADR 0009: Library as the unified clipboard surface

- **Status:** Accepted and shipped to Release (2026-12-05).
- **Date:** 2026-12-04 (accepted 2026-12-05)

## Context

Copyloom has two windows onto the same history: Quick Paste (⌃⌘V, a
non-activating panel built for "find it, paste it back") and the Library
(⌃⌘L, a full window for browsing, collections, the inspector, transforms and
editing). The question is whether one surface could do both jobs, so that
there is one place to learn, without making the quick job slower or less
safe. The trial answers it with evidence on the owner's Mac before any
deletion or cutover.

## Decision

In both **Debug and Release builds**, `⌃⌘V`, `⌃⌘L`, and the menu bar's
**Open Library** entry all summon the Library as Copyloom's single,
non-activating floating clipboard surface. The separate Quick Paste panel UI
(`QuickPastePanelController`, `QuickPasteView`, `QuickPasteModel`) is retired;
`QuickPasteFeature` stays for `PasteQueue` and `PostEventAccess`.

1. **One window, no new engine.** The Library keeps its sidebar, list and
   cards, collections, inspector, transforms and editing. Delivery goes
   through its own instance of Quick Paste's `PasteCoordinator`, with the
   shared marked `PasteboardClipCopier` and the same permission read. The
   window controller prepares that coordinator with the summon's target at
   every delivery. There is no third screen, and search and ranking are unchanged. `QuickPasteFeature`
   stays: it also holds the Paste Queue and the access logic.
2. **Summon.** The frontmost app is read before Copyloom activates, and it is
   the only paste target (T5). It is forgotten as soon as another app comes
   to the front while the window stays open; after that, Return copies only
   until the next summon. A summon while Copyloom itself is frontmost (a
   sheet, or Settings) keeps the open window's target, and a summon during
   an in-flight paste is ignored. The permission is read fresh at every
   summon. The Library window then behaves as follows:
   - Hidden: a fresh summon opens History, clears the search, focuses it and
     selects the first visible result (pinned first; density and size kept).
   - Visible behind another app: it comes forward with nothing reset, and the
     new target is taken.
   - Already frontmost and key: it dismisses.
   - A sheet open or an edit in progress: a summon never resets it, and a
     selection made while results load is kept. The reset happens before the
     window shows. Return or ⌘1–9 pressed before the results land waits for
     them.
3. **Keys, only while browsing.** The window intercepts keys only when no
   sheet is attached, no other text editor has focus, and the search field
   isn't composing (marked text). In those cases Escape and Return belong to
   the control first. The keys:
   - ↑/↓ move the selection from the search field.
   - Return delivers. The UI says "Paste to <app>" when there is a target and
     automatic paste is available; otherwise it says "Copy".
   - ⌘Return copies only. ⌥Return pastes as plain text.
   - ⇧Return adds the selection to the Paste Queue. ⌃⌥V (Paste Next) is
     untouched.
   - ⌘1–9 act on existing rows only.
   - ⌘F focuses search. In Quick Paste, ⌘F toggles favourite instead.
   - Escape clears a non-empty search first; otherwise it hides the window and
     re-activates the target without writing the pasteboard.
4. **Current query, intentional focus.** Return and ⌘1–9 deliver from the
   newest query's results, debounce included, never a selection left over
   from earlier text. If Copyloom loses focus during a delivery before the
   hand-back, the person chose another app: the paste becomes a copy, and
   neither the delivery nor the dismissal reactivates the target.
   `PasteCoordinator`'s `mayHandBack` check (default "yes") carries this;
   only the Library passes one. In Debug builds the menu shows one
   "Open Library".
5. **Honest outcomes.** The coordinator's existing T5 checks are reused
   as-is, with no retargeting. If the target app quits, another app comes to
   the front, or permission is off, the result is copy-only with the
   coordinator's status, never a claimed paste. A clip whose payload can't be
   loaded (say a missing image) fails before anything is written: no use is
   recorded and the window stays open with a fixed error. Copy-only never
   asks for a new permission.
6. **Model seam.** `LibraryModel` owns `setDelivery`, `summon`,
   `moveSelection(by:)`, `activate(index:)`, `activateSelected(mode:)`,
   `updateQuery`, `settledSelectionID`, `appDidResignActive`, `beginHandBack`,
   `pasteTargetName`, `deliveryError`, `cycleSection(by:)`, and `loadMore()`.
   `ClipDelivering` and `ClipDeliveryMode` live in `ClipDomain`, restoring
   ADR 0005 §1's package boundary (`LibraryFeature` does not depend on
   `QuickPasteFeature`).
7. **Search debounce.** The model owns it: 40 ms with a delivery wired, 150 ms
   otherwise.
8. **Non-activating floating panel.** On the owner's AeroSpace setup an
   activating window switched workspaces to show itself. The Library clipboard
   surface is hosted in a non-activating floating `NSPanel` (`level = .floating`,
   `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]`);
   leaving is detected via `NSWorkspace.didActivateApplicationNotification`,
   and the target must still be frontmost (or Copyloom) at hand-back. Live
   AeroSpace verification (`P1`, `P3`, `P4`, `P6` sheets/typing/Escape) passed
   with zero workspace jumps.

Out of scope: capture, schema, ranking, entitlements and dependencies.

## Evidence

The evidence is in [docs/validation/library-surface-trial.md](../validation/library-surface-trial.md):

- red–green model tests across `LibraryModelTests` and `PasteQueueTests`;
- light and dark renders via `COPYLOOM_PREVIEW=1`;
- the `COPYLOOM_PREVIEW=measure` latency comparison;
- live AeroSpace verification (`P1`, `P3`, `P4`, `P6`, `⌘[`/`⌘]`, `⇧↵` Paste Queue tray).

## Consequences

- Quick Paste's panel and view (`QuickPastePanelController`, `QuickPasteView`,
  `QuickPasteModel`) are removed (~1,100 net lines deleted), while
  `QuickPasteFeature`'s `PasteQueue` and `PostEventAccess` stay.
- Summoning never activates Copyloom, keeping target-app focus, native Spaces,
  and AeroSpace workspaces untouched.
- One menu entry (`Open Library`, `⌃⌘V`) and one consistent keyboard grammar
  across all clip browsing, transforms, collections, and Paste Queue workflows.

# Library as the clipboard surface: trial validation

_Design: [ADR 0009](../decisions/0009-library-as-clipboard-surface-trial.md) (Accepted)_
_Status: Accepted and cut over to Release (2026-12-05); full live AeroSpace
gate (`P1`–`P6`), `<80 ms` warm summon, `⌘[`/`⌘]` section cycling, and `⇧↵`
Paste Queue tray verified on installed signed Release (`ea5669f`)._

## Automated evidence

- **Model tests.** `LibraryModelTests` gained nine tests. All but the
  collection test were written to fail first:
  - A summon opens History with the first result selected (pinned first),
    whatever section was open.
  - Return delivers the selection, records one use and dismisses.
  - A failed delivery (a missing image, say) records no use, stays open and
    shows a fixed error.
  - Arrows clamp within the results. ⌘1–9 on a row that doesn't exist
    delivers nothing and keeps the selection.
  - A search that leaves nothing selected selects its first result.
  - Return pressed before a summon's results land waits, then pastes the
    first new result.
  - A summon drops the last session's list at once (loading), so arrows
    can't pick a stale clip.
  - Deleting the selected clip selects its neighbour.
  - A saved collection item is delivered by opening the collection and
    pressing Return. This test passed on its first run; removing the
    select-first rule makes it fail.
- **Renders.** `COPYLOOM_PREVIEW=1` renders, in light and dark:
  - `library-list-*`, with the "↩ Paste to TextEdit · ⌘↩ Copy · ⇧↩ Queue ·
    esc Close" hint bar and a full-width **Paste to TextEdit** button above
    the inspector actions;
  - `library-cards-*`, in the copy-only state ("↩ Copy · esc Close", with no
    paste button).

  The export/import round trips print the lines `docs/testing.md` expects.

## Follow-up: current-query delivery and focus loss (2026-12-04)

**Current query.** The model now owns the search debounce (`updateQuery`):
40 ms as the clipboard surface, 150 ms in Release's Library as before. A
Return, ⌘1–9 or ⇧↩ waits until the list has settled (no load running, no
debounce pending) and picks from those results. Every list load (summon,
the view's own refresh, a typed query, a section, collection or smart
collection) ends in the same place, so all of them count. Text typed after
Return (or ⇧↩) is applied once that pick ends and can't change it; after a
paste that closed the window it is dropped. A new scope (summon, section,
collection, smart collection) replaces the typed query, pending or deferred,
and on the clipboard surface clears the field, so the field always shows
what Return uses. On Return
and ⌘1–9 the window also hands the model the search field's live text,
because SwiftUI's copy of it can lag fast typing. With no matches, or no
such row, nothing is written, no use is recorded and the window stays open.

**Focus loss mid-delivery.** Copyloom resigning active during a delivery,
before the hand-back, counts as the person choosing another app.
`PasteCoordinator` gained one check (`mayHandBack`, default "yes"; only the
Library passes one). It is asked after the payload load and permission read,
just before it would activate the target. When the person left, the paste
becomes a copy with "Copied; another app came to the front, so nothing was
pasted.": nothing is activated and no ⌘V is posted. The dismissal doesn't
return focus to the target either. The resignation caused by the planned
hand-back doesn't count. The final foreground check, missing-payload/no-use
and permission-off copy without a prompt are unchanged. Quick Paste and
Paste Next use the default check, so their behaviour is unchanged.

**Menu.** In Debug builds the menu shows one "Open Library" (⌃⌘V) in place
of "Open Quick Paste" plus "Open Library". It opens the Library or brings
it forward and never closes it; ⌃⌘V and ⌃⌘L both still toggle it.
Release keeps both entries. The menu has no automated check.

**Red–green, at the `LibraryModel` seam with synthetic clips.** These ran
first against placeholder APIs with the old semantics (the debounced search
not awaited, the hand-back always allowed, dismissal always restoring focus):

| Test | Red against the old semantics | Green |
|---|---|---|
| Return right after typing delivers the typed query's result, never the old selection (primary and copy-only) | delivered the old selection | delivers only the match |
| Return after typing a query with no matches writes nothing and stays open | delivered the old selection | nothing delivered, no use, not dismissed |
| ⌘1–9 right after typing counts rows of the typed query's results | row 2 of the old list delivered | absent row does nothing; row 1 is the match |
| Focus leaving Copyloom mid-delivery refuses the hand-back and doesn't restore focus | hand-back allowed, focus restored | refused, not restored, no paste offer |
| The planned hand-back isn't mistaken for the person leaving | (passed: a guard against overcorrecting) | allowed, focus restored |
| Return still delivers when the view's first-show refresh supersedes the summon's load (the second search held open by a gate) | nothing delivered | the newest clip |
| Return right after opening a collection waits for its items | nothing delivered | the collection's item |
| A query still in its debounce doesn't replace a collection opened after it | the query's match delivered | the collection's item |
| Text typed after Return doesn't change the clip Return picked | nothing delivered (new text, no match) | the match for the text at Return |
| ⇧↩ right after typing queues the typed query's selection | the old selection | the match |
| Picking a collection clears the typed search, so Return uses the collection | the field's old query ran and replaced the collection | the collection's item; the field is cleared |
| ⇧↩ queues the selection for the text at the press, not text typed after it | waited for the later text | the match for the text at the press |
| A Return pressed while ⇧↩ waits still delivers | nothing delivered | both act on the typed query's match |
| A second ⇧↩ while the first waits queues nothing more | (passed: a guard) | one queued |
| A failed delivery keeps its error even if the person typed meanwhile | error cleared at once | error shown |
| Text typed during a paste that closed the window still applies when sent again | the old results were pasted | the typed text's match |

The first five rows came from the follow-up itself; the rest came from its
two review rounds and each ran red against the code before its fix. Two
fixes from the second round have no red–green test:

- A summon now starts a new load generation, so a load left over from the
  last session can't fill the fresh list or wake a waiter. The race needs
  the old load to land in the single turn between the reset and the
  summon's own load; I couldn't order that deterministically, and a test
  that passes either way was dropped.
- The window clears the search field itself before showing, ahead of
  SwiftUI, so a Return in that first turn can't read the old text. This is
  AppKit, so check F8 covers it.
- A copy-and-paste whose ⌘V can't be posted after the window hid (the
  coordinator throws only from creating the keystroke) counts as copied in
  the Library's delivery adapter, rather than leaving an error on a hidden
  window. Quick Paste's handling of that throw is unchanged.

Left as is from the third round, with reasons:

- SwiftUI clears its copy of the query a turn after a summon. A keystroke
  would have to land between the summon and SwiftUI's next update to be
  wiped, and SwiftUI flushes that update before the next event is
  dequeued. F9 checks it on the signed app.
- After a failed delivery, applying text typed meanwhile can move the
  selection while the error is still shown. The error now stays until the
  person selects or delivers again, because clearing it hid real failures.
- The round cap (three) is reached, so the third round's fixes have not
  been reviewed again.

**What these tests prove, and what they don't.**
- The model only delivers clips from the newest query's results.
- The model refuses the hand-back, and tells the dismissal not to restore
  focus, once it has been told Copyloom lost focus mid-delivery.
- They don't prove the AppKit side:
  - that `didResignActive` arrives in time;
  - that the coordinator's check sits before every activation;
  - that the search field's live text matches what was typed;
  - that no ⌘V reaches either app.

  No test touches the system pasteboard or posts events. Checks F1–F5 below
  cover these.

`./scripts/ci.sh`: "Test run with 102 tests in 18 suites passed" (the
Library suite is at 84), "Copyloom checks passed." `COPYLOOM_PREVIEW=1`:
"preview done", with the import round-trip lines as expected.

## Measurement: Quick Paste vs the Library

`COPYLOOM_PREVIEW=measure` adds 1,000 synthetic text clips (three match the
typed term) to the preview store. It drives both real windows in one process
on the same data, for 13 rounds each, then deletes the clips it added.

- **Open** is the time from the call a shortcut makes until the window is on
  screen with its results loaded and the first one selected.
- **Typing** is the time from five characters arriving in the focused search
  field until the three matching results are listed with the first selected.

The first round creates the windows, so it is reported apart from the warm
rounds.

Mac15,12 (M3, 16 GB), macOS 27.2.1, Debug build, 2026-12-04. Three runs on
the final code; each cell is the range of the three warm medians (n = 12
each):

| | Quick Paste | Library (trial) |
|---|---|---|
| Open, warm | 73 ms | 157–175 ms |
| Open, first | 42–58 ms | 261–395 ms |
| Typing → updated selection, warm | 58–59 ms | 163–175 ms |
| `LibraryModel.search` alone | — | 19 ms |

Three runs on the final follow-up code: Quick Paste 71–73 / 55–57 ms; the
Library 193–199 / 121–127 ms (open / typing, warm medians).
Like every number here, these are in-process harness timings, not hotkey
latency.

One more run after the round-3 fixes gave Quick Paste 75 / 57 ms and the
Library 192 / 128 ms (open / typing): runs vary by about ±20 ms.

Before the summon reset moved ahead of showing the window, warm open
measured 198–204 ms in five runs.

How to read this:

- **Typing.** The Library spends roughly 130–150 ms in the view after a
  20 ms query. The likely causes are the toolbar search field, the List going from
  200 rows to 3, and the inspector; none has been profiled. Before the
  debounce change (150 ms → 40 ms), warm typing measured 238 ms.
- **Activation isn't in these numbers.** A process started from a terminal
  isn't allowed to activate, so the Library window was never key (0/13).
  Quick Paste's panel doesn't need activation and was key in 13 of 13 rounds.
  A real shortcut press activates Copyloom, which adds time not measured
  here.
- **Search focus.** The harness waits up to 300 ms, untimed, for each
  window's own search focus before typing. Quick Paste's first open after
  launch didn't focus its search in any run (1/13, the same round each time),
  so the harness focused it. The Library focused its own search every time.

## Owner checklist (all pending)

Run the signed Debug app (`scripts/run.sh`, which quits the installed copy:
they share the global shortcuts), with synthetic or throwaway clips only.
Re-grant Accessibility for the new Debug binary first. Record the outcome
next to each item.

| # | Check | Expected |
|---|---|---|
| L1 | TextEdit frontmost, ⌃⌘V, Return | Library opens on History with the first clip selected; the footer says "Paste to TextEdit"; Return pastes into TextEdit and the Library hides |
| L2 | Same in Notes | Pastes into Notes |
| L3 | ⌃⌘V, then ⌘Return | Clipboard holds the clip; nothing is pasted; focus returns to the app |
| L4 | ⌃⌘V, then Escape (search empty) | Library hides, focus returns, the clipboard is unchanged |
| L5 | Library open, click TextEdit, ⌃⌘V | The Library comes forward, not hidden, with search, scroll and selection intact; the footer names TextEdit |
| L6 | Accessibility off, ⌃⌘V | Footer says "↩ Copy"; Return copies with a copy-only status; no prompt |
| L7 | ⌃⌘V from TextEdit, quit TextEdit, Return | Copy-only status; nothing is pasted anywhere |
| L8 | ⌃⌘V from TextEdit, ⌘-Tab to Notes, click back on the Library | Footer says "↩ Copy" (the target was forgotten); Return copies only and pastes nowhere |
| L9 | TextEdit full screen in its own Space, ⌃⌘V, Return | Note where the Library opens and whether the Space switches; the paste lands in TextEdit or is honestly copy-only |
| L10 | Rename a collection (sheet) and type a tag; press Return and Escape in each | The sheet or field handles both keys; nothing pastes; the Library stays open |
| L11 | Japanese IME in search; Return while composing | Commits the composition; doesn't paste |
| L12 | Shortcut to first usable result, by feel and with `log stream --predicate 'subsystem == "io.github.imrajyavardhan12.copyloom.debug" AND category == "Library"'` (`summon-ready`) next to `quickpaste panel-show` | Record both numbers |
| L13 | The three jobs: a recent clip with no typing (⌃⌘V, Return); two similar snippets told apart with ↑/↓ and the inspector; a clip pasted from a collection | Each works without the mouse, except for picking the collection |

## Owner observations (2026-12-05, signed Debug app, activating window)

A first, partial session on the owner's Mac, which runs the AeroSpace tiling
window manager. Only these were observed; every other row stays pending.

- **Accessibility.** The first summon showed "↩ Copy" with no prompt while
  the grant was attached to an older ad-hoc Debug build. After re-adding the
  exact binary and reopening the same build, the menu said "Automatic Paste
  Enabled". (The no-permission state behaved as L6 expects, but L6's Return
  was not run.)
- **Paste target named.** Summoned from Brave, Rex and TextEdit, the footer
  and the inspector button named that app ("Paste to Brave Browser", "Paste
  to Rex", "Paste to TextEdit").
- **Workspace switch (fail).** Summoned from Brave, the Library showed
  "Paste to Brave Browser", but AeroSpace switched to another workspace just
  to show it: the workspace the window was first opened on. Return pasted
  into Brave's search bar and AeroSpace took the owner back to Brave's
  workspace. The daily Quick Paste panel opens on the current workspace with
  no switch.

This is a real AeroSpace observation, not a native full-screen or Spaces
result: L9 (full screen in its own Space) is still pending, as are L1–L5,
L7, L8 and L10–L13, and F1–F9.

## Panel experiment (2026-12-05): AeroSpace P1/P3/P4 passed

The question: can the same Library appear where the person is, take the
first typed character, and deliver or dismiss without a workspace round
trip? In Debug builds the clipboard surface is hosted in a non-activating
panel with Quick Paste's behaviour (floating level, on every Space, key
without activating Copyloom). The sidebar, list and cards, inspector,
editing and queue are the same `LibraryView`. Release's standalone Library
stays a normal window.

Live AeroSpace verification (2026-12-05, signed Debug build `1f0d31a`):

- **P1 (Workspace 1 / Brave Browser):** `⌃⌘V` opened `History` (`frontmost = false`), workspace stayed `1`, `aerospace list-windows --all` did not tile or bind the panel, and typing `"copyloom"` landed every character from character 1 in the search field.
- **P3 (Workspace 3 / Rex, after Workspace 1 created the panel):** `⌃⌘V` opened `History` on Workspace `3` with no jump back to Workspace `1`.
- **P4 (Escape):** cleared search then closed the panel with no workspace switch.
- **Live latency (`/usr/bin/log`, `count=3`):** cold `summon-ready` `500.45 ms`; warm `196.48 ms` / `199.54 ms`.
- **P6 (2026-12-05, signed Debug build `c8c6ed2`):** Opening `New collection → New Collection` opened a sheet inside the floating panel without activating Copyloom (`frontmost = false`), typing `"Draft"` landed in the sheet's text field with zero AeroSpace workspace jump (`ws = 3`), and `Esc` dismissed only the sheet while keeping the Library panel open (`windows = 1, sheets = 0`); a second `Esc` dismissed the panel cleanly.
- **Additional live checks (`c8c6ed2`):** `⌘]` / `⌘[` cycled `History → Favorites → History`; `⇧↵` queued the selected clip and revealed the clickable `1 queued` footer pill; typing `type:` exposed a vertical-collapse layout bug in `FilterSuggestionBar` (horizontal `ScrollView` squeezed by `ContentUnavailableView` under the toolbar scroll-edge blur), fixed in `fa9c149` by placing the bar above `SurfaceHint` with `.fixedSize(horizontal: false, vertical: true)` and a calm `"Choose a filter"` prompt.
- **Cutover (`6db2e47`):** Promoted the floating Library panel to Release, moved `ClipDeliveryMode` / `ClipDelivering` into `ClipDomain`, and retired `QuickPastePanelController`, `QuickPasteView`, and `QuickPasteModel` (-1,093 net lines). Both `./scripts/ci.sh` and Release `xcodebuild` passed cleanly.
- **Performance & reliability follow-up (2026-12-06):**
  - Warm clean-History summon keeps rows mounted during refresh, prefetches SQLite off-MainActor in parallel with `orderFrontRegardless()` (`load=0.00ms` after `show`), replaces 60 per-row `TimelineView`s with a single shared `MinuteClock`, and skips warm-summon `NSToolbar` spinner churn.
  - `COPYLOOM_PREVIEW=measure` (Debug, 1,000 synthetic clips, 13 rounds): cold `summon-ready` dropped `572.98 ms → 262.09 ms`, warm `load` wait dropped `118.66 ms → 0.00 ms`, warm typing dropped `209.0 ms → 164.2 ms`.
  - Installed signed Release (`1d761eb` / `ea5669f`) live check (2026-12-07, Accessibility granted):
    - **Latency (`/usr/bin/log`, `count=60`):** cold `116.24 ms`; warm `81.14 ms / 80.37 ms / 76.31 ms` (`load=0.00ms`).
    - **P2 (Workspaces `3` and `9` / TextEdit):** `⌃⌘V` → filter → `Return` pasted the exact clip into TextEdit on both workspaces with zero AeroSpace jumps (`3 → 3 → 3`, `9 → 9 → 9`).
    - **P5 (Mid-delivery focus switch, T5):** switching focus to Finder during the `120 ms` settle window aborted `⌘V`, left TextEdit empty, did not reactivate TextEdit (`front=Finder`), and reported `"Copied; focus changed before automatic paste."`.

Paste safety with the panel:

- Copyloom never becomes active, so leaving is seen as another app
  activating (`NSWorkspace.didActivateApplicationNotification`), not only
  `didResignActive`. An app other than the target and Copyloom coming to the
  front while the Library is open or delivering forgets the target (Return
  copies only) and refuses a hand-back already under way. The target is
  never replaced except by a new summon.
- Just before the coordinator would activate the target and post ⌘V, the
  frontmost app must be the target or Copyloom (a sheet or Settings);
  otherwise it's copy-only with the existing "another app came to the front"
  status. This runs in the same synchronous step as the activation.
- Dismissal (Escape, after a copy or paste) never activates the target: the
  panel never took focus.
- A second summon from the same app closes the Library; from another app it
  takes that app as the new target (a new summon, not a retarget).
- Unchanged: Escape writes nothing, ⌘Return copies only, missing-image
  errors, latest-query Return, editor/IME/sheet key routing, the final
  foreground check before ⌘V, Quick Paste and Paste Next.

Automated: `./scripts/ci.sh` ("Test run with 102 tests in 18 suites passed",
"Copyloom checks passed.") and a Debug `xcodebuild` (succeeded), with
nothing launched. No model logic changed: the new decisions are process-ID
comparisons in the AppKit controller, which has no test seam in
`docs/testing.md`; the model consequences (focus loss refuses the hand-back,
no focus restore) are covered by the existing tests. No renders or
measurements this time: `COPYLOOM_PREVIEW=1` registers the global shortcuts,
and the measure harness makes windows key, so neither is safe while the
daily copy runs. Nothing here shows the workspace behaviour.

Manual gate (signed Debug app, AeroSpace, coordinated with the owner):

| # | Check | Expected |
|---|---|---|
| P1 | From workspace A (say Brave), ⌃⌘V, type at once | The Library appears on A with no workspace switch; the first character is in the search field |
| P2 | Return | Pastes into the app on A only; no switch |
| P3 | From workspace B (another app), repeat P1–P2 | Appears on B, pastes into B's app only |
| P4 | ⌃⌘V, Escape | Closes with no clipboard write and no workspace switch |
| P5 | ⌃⌘V from TextEdit, pick a large clip, Return, at once click another app | No ⌘V in either app; TextEdit isn't brought back; the status says copied |
| P6 | If P1–P5 pass: inspector selection, rename a collection (sheet), type a tag, Japanese IME in search | The sheet and fields keep their keys; nothing pastes |

Stop if it still switches workspaces or needs broad rework.

## Signed-Debug follow-up checklist (pending)

Synthetic clips only, in the signed Debug app, coordinated with the owner
(the daily copy shares the shortcuts).

| # | Check | Expected |
|---|---|---|
| F1 | Recent item: TextEdit frontmost, ⌃⌘V, Return at once | The newest clip pastes into TextEdit once |
| F2 | Similar snippets: ⌃⌘V, ↑/↓ between two near-identical clips, read the inspector, Return | The one shown in the inspector pastes |
| F3 | Saved collection: ⌃⌘V, open a collection, Return | That collection's item pastes |
| F4 | Rapid type then Return: with History loaded, type a term matching one other clip and press Return immediately; then a term with no matches, then Return | The match pastes once, never the old selection; with no matches nothing changes on the clipboard and the Library stays open |
| F5 | Focus switch mid-delivery: ⌃⌘V from TextEdit, pick a large image clip, Return, then at once click Notes | The clip may be on the clipboard; the status says another app came to the front; TextEdit isn't reactivated; nothing is pasted into Notes or TextEdit |
| F6 | Menu (Debug) | One "Open Library" entry with ⌃⌘V; choosing it with the Library frontmost keeps it open; ⌃⌘L also opens it; Paste Next unchanged |
| F7 | Rapid type then ⇧↩, then ⌃⌥V into TextEdit | The typed query's match is queued and pasted, not the old selection |
| F8 | Type a term, press Return, keep typing | The match for the text at Return pastes; the later keys don't change it |
| F9 | ⌃⌘V then type at once; also ⇧↩ then Return quickly | The first typed character is kept; the queued clip is queued and the Return still pastes |

## Known gaps (open)
- **⌥Return with no target.** It copies plain text, but the menu status says
  the original app is no longer available.
- **Stale error on bring-forward.** A Library brought forward from behind
  another app keeps a delivery error from before.
- **Post-hide ⌘V failure.** If posting ⌘V fails after the window hid, the
  Library counts it as a copy (use recorded, no error on a hidden window)
  but shows no status line. Quick Paste is unchanged: no use recorded.
- **Preview mode shortcuts (fixed 2026-12-05).** `COPYLOOM_PREVIEW=1` and
  `measure` now skip registering ⌃⌘V, ⌃⌘L and ⌃⌥V so offscreen snapshot
  renders never interfere with the installed daily copy (`live` keeps them).
- **Panel risks (pending P1–P6).** Whether AeroSpace leaves a non-activating
  floating panel alone as it does Quick Paste's; whether sheets, menus and
  IME behave in a panel while another app is active; a sheet or alert that
  activates Copyloom makes the next Return copy only if focus then moves
  to the target; a 1120×720 floating panel covers other windows until
  dismissed.
- **Code review.** Three `/code-review` rounds ran on the trial (findings
  fixed each time); the follow-up had its own round (see the report).

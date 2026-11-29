# M2 Previous-App Automatic Paste Validation

_Date: 2026-08-29_

_Status: implementation complete; clean permission-grant end-to-end check pending_

## Implemented behavior

- Quick Paste records the frontmost `NSRunningApplication` before the nonactivating panel opens and retains that wrapper strongly until delivery completes.
- Enter writes the selected clip to `NSPasteboard`, hides the panel, reactivates only that retained application, waits for confirmed frontmost status plus a short key-focus settling interval, rechecks post-event permission, and posts Command-V through `CGEvent`.
- Command-Return is always copy-only and never requests Accessibility.
- Missing/terminated/unresponsive targets and missing/revoked permission degrade to copy-only with a content-free status.
- The menu exposes **Enable Automatic Paste…**. It explains exactly why Accessibility is needed before calling the system request API. No Input Monitoring is requested.
- Permission setup is presented after the status-menu click has completed so that the originating event cannot activate the alert's default action.

## Automated evidence

Quick Paste model tests verify primary and explicit copy-only delivery-mode routing, use tracking, dismissal, search, navigation, pin, and delete behavior. Repository tests cover migration 003, last-used/use-count updates, and FTS-safe soft deletion.

## Signed-host diagnosis and corrections

A red-capable TextEdit harness now verifies the clipboard value and target text with explicit failure branches. It found two independent conditions:

1. The selected clip was written correctly, but the first implementation retained the target `NSRunningApplication` weakly. The wrapper disappeared before delivery and Copyloom correctly reported `Copied; the original application is no longer available.` The coordinator now holds the target strongly for one panel session and clears it after delivery.
2. After rebuilding/resetting the ad-hoc development app, Copyloom's own post-event permission was absent. Copyloom copied successfully and reported that automatic paste must be enabled. An explicit menu setup action now makes this state visible and recoverable.
3. Two stale development processes were simultaneously running from the same bundle path, producing two icons; the older process could retain the hotkey while the newer process showed the UI. `scripts/run.sh` now terminates all Copyloom processes before launch and `scripts/check-menu-bar.sh` fails unless exactly one process/status item exists.

Command-Return has passed the real signed-host copy-only path. Clipboard content, panel dismissal, foreign keys, and FTS integrity were verified with synthetic fixtures and cleaned afterward.

A previous draft of this document claimed a TextEdit paste success. That result is withdrawn: the shell harness used a standalone `[[ ... ]]` assertion whose failure did not terminate that command as assumed. The harness now uses explicit `if`/`exit` failure branches, which exposed the issues above.

## Permission boundary

The driving Terminal/System Events process has Accessibility for test automation. Copyloom's ad-hoc development signature may require its own Accessibility grant to be re-enabled after rebuilds. The user must choose **Enable Automatic Paste…** and enable Copyloom under **System Settings → Privacy & Security → Accessibility** before the final Enter-to-TextEdit pass is recorded.

## Live permission status (2026-11-28, macOS 27.2.1, Mac15,12)

The maintainer switched Copyloom off in Accessibility while it ran (`1ccdc05`): the menu and Settings kept saying **Automatic Paste Enabled**. `CGPreflightPostEventAccess()` keeps the answer the process started with, so re-reading it can't follow the switch.

A temporary Debug-only probe printed, once a second, `CGPreflightPostEventAccess` (cg), `IOHIDCheckAccess` for PostEvent and ListenEvent (0 granted, 1 denied, 2 unknown) and `AXIsProcessTrusted`/`AXIsProcessTrustedWithOptions(nil)` (ax) while the maintainer used the switch in **Device Control and Data Access**. The Debug build was signed with the Apple Development identity for this: an ad-hoc build's entry names one binary's hash, so after a rebuild the switch shown on applied to nothing, and every API read false throughout.

| Moment | cg | hidPost | hidListen | ax |
| --- | --- | --- | --- | --- |
| After `tccutil reset`, no entry | false | 2 | 2 | false |
| **Enable Automatic Paste…** (`CGRequestPostEventAccess`) | false | 1 | 2 | false |
| Switched on, same process | false | 1 | 2 | **true** |
| Reopened | true | 0 | 0 | true |
| Switched off, same process | true | 0 | 0 | **false** |

Only Accessibility trust follows the switch; the CoreGraphics and IOHID answers are the launch ones. `PostEventAccess` is therefore: not trusted now → not granted; trusted now and at launch → granted; trusted now but not at launch → reopen to finish.

| Step (Debug build, team-signed) | Expected | Outcome |
| --- | --- | --- |
| Launched with the switch on | **Automatic Paste Enabled** | pass |
| Switch turned off, menu opened | **Enable Automatic Paste…** | pass |
| **Enable Automatic Paste…** → **Open Accessibility Settings** while the process started with access | System Settings opens | fail on the first build (it trusted `CGRequestPostEventAccess`'s launch answer); pass after the fix |
| Switch turned on, menu opened | **Reopen Copyloom to Finish Enabling Paste**; status "Quit and reopen Copyloom to finish enabling automatic paste." | pass |
| Reopened | **Automatic Paste Enabled** | pass |
| Enter into Notes after the reopen, and Paste Next | Pastes | pending on the installed copy |

## Deferred

- clean grant/revocation confirmation after the current user enables Copyloom;
- sleep, fast-user-switch, full-screen/Spaces and target-termination matrix;
- rich-text versus plain-text representation selection;
- configurable shortcut and primary-action preference.

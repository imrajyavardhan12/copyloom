# Open at Login Validation

_Status: implemented; live checks pending on the installed copy_

## Implemented behavior

- Settings → General → **Open Copyloom at login**, off by default. Turning it on calls `SMAppService.mainApp.register()`, turning it off `unregister()`.
- The switch always shows what `SMAppService.mainApp.status` reports, read again when the tab appears, when Copyloom becomes active and before every change, so a change made in System Settings → General → Login Items shows up.
- `requiresApproval` (registered but not allowed, which is how macOS commonly reports a switch-off in Login Items) shows the switch off, a note, and **Open Login Items Settings**; turning the switch on in that state opens Login Items, since only the user can allow it there. A change counts as failed when macOS's answer afterwards differs from what was asked, whether or not the call threw; the switch springs back to the reported state with a fixed message, cleared once the answer changes, and only the error code is logged.
- Debug builds ("Copyloom Debug") show the switch disabled: they would start beside the installed copy at login and both would claim the same shortcuts.

## Automated evidence

`OpenAtLoginModelTests` (14 tests, fake `LoginItemService`): reported states, on, on-but-needs-approval, off, failures judged by macOS's answer afterwards (a register that returns but leaves the app unregistered fails; one that throws but ends waiting for approval does not), a warning cleared once the answer changes or the request already matches and kept by a refresh that finds nothing changed, approval shown as off, refresh after an outside change, and the unavailable Debug state. The switch keeps its own position and is set back to the model's after each click, so a failed change springs back; that part is checked live.

## Live checks (installed copy, `./scripts/install.sh`)

| Step | Expected | Outcome |
| --- | --- | --- |
| Settings → General on a first launch | Switch off; "Copyloom starts only when you open it." | pending |
| Turn the switch on (keyboard: Tab to it, Space) | Switch stays on and keeps focus; System Settings → General → Login Items lists Copyloom under Open at Login | pending |
| Restart the Mac and log in | One Copyloom menu-bar item appears without opening it; capture state as before | pending |
| Switch Copyloom off in Login Items, return to Copyloom Settings | Switch shows off; if macOS reports it as needing approval, the "isn't allowed" note and **Open Login Items Settings** show too | pending |
| With it switched off in Login Items, turn the Copyloom switch on | Login Items opens; the Copyloom switch stays off until it's allowed there, then shows on when you return | pending |
| Turn it on again, then off in Copyloom | Copyloom leaves the Login Items list; after a restart it doesn't start | pending |
| Copyloom Debug (`./scripts/run.sh`), Settings → General | Switch disabled with the Debug note | pending |
| Preview images `settings-general-light/dark.png` | Layout fits; text readable in both themes | pending (the terminal couldn't read the sandbox container) |

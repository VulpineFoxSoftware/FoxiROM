# Memory

## Apps which don't start at boot

Some apps of the system start at every boot only to notice that they have nothing to do. `BootReceivers.java`
(frameworks/base) is the list of them, with the reason when each one is needed. They still work if something else starts
them. "Not starting" in the log shows which ones were left out.

The backup apps have to start once at boot, because Android asks them for their names. If backup is off they are stopped
30 seconds later (`UserBackupManagerService`).

## Privacy Sandbox

Google's advertising services in Android are off, and don't start. "Privacy Sandbox" in the developer options turns them on
after a restart. It changes the switches which the services check themselves, for example `global_kill_switch` in the
namespace `adservices` of `device_config`. Google's Play services can't change them.

## Wallpaper & style

Its previews need more than 100 MB. 8 seconds after the user left the app, `BackgroundActivityReleaser.java`
(ThemePicker) lets Android save the page and remove it from the memory. It's created again when the user comes back. This
doesn't happen while another app is open for it, like the photo picker.

## Pinned files

`PinnerService` locks the app for the recents and gestures in the memory, so it's always fast. That's the one which
SystemUI uses at the moment (`foxirom_active_recents_app`), and it changes together with it. WebView isn't pinned.
`dumpsys pinner` shows what is.

## Garbage collection

`IdleGcService` (frameworks/base) collects the garbage of the system server and of all apps which aren't cached:
30 seconds after the boot, and 10 seconds after the screen turned off, unless it's on again by then.

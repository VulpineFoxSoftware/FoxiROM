# Google's APEX modules

Parts of Android are modules (APEX) which Google can update without a new ROM. FoxiROM has its own versions of them. With
"Allow Google-signed APEX modules" in the developer options, modules signed by Google can replace them, for example from
Google Play system updates. When it's turned off, the ones of the ROM are used again. Both need a restart.

A module from Google doesn't have the changes of FoxiROM. The features still work, because the important parts are in the
framework and in the settings, which Google can't replace. Only some pages look different.

## PermissionController (`com.google.android.permission`)

It shows the permissions and the default apps. Our changes are in `patches/rom/packages/modules/Permission`.

| | Module of the ROM | Module of Google |
|---|---|---|
| Recents app, in the default apps | "Recent apps and gestures", with the icon and the name of the app | "More defaults", opens the same page |
| Root permission | in the main lists | in "Additional permissions" |
| Icon of the root permission | `#` | `#` |
| Allow root, choose the recents app | yes | yes |

This comes from the code of AOSP, nobody tested it with Google's module yet.

## For new patches

A patch in `patches/rom/packages/modules/` is gone when Google's module is used. So it should only change how something
looks. What a feature needs to work belongs into the framework, the settings, or an app of the ROM.

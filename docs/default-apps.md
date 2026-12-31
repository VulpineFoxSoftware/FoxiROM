# Default apps

`com.android.overlay.roles` (`packages/overlays/RolesOverlay` in frameworks/base) turns on all roles which Android has a
switch for, like Notes. It can't be turned off. The settings only show a role if there is an app for it.

## Recents app

Settings > Apps > Default apps > "Recent apps and gestures" lets another launcher do what QuickStep does. It only appears
if one from the list in `RecentsApps.java` (frameworks/base) is installed with the right key: the Pixel Launcher, or
Lawnchair (`app.lawnchair`, `app.lawnchair.nightly`, `app.lawnchair.play`). While it is selected it gets all permissions
which Android reserves for the recents app. Pounce keeps them too, and takes over if the other launcher is missing or
fails 3 times in 5 minutes. It looks different with [Google's PermissionController](google-apex.md).

It changes without a restart. `RecentsAppService` checks the permissions and overlays of the old and the new launcher
again and stops both, because access to hidden APIs only changes for new processes. Then it empties the global setting
`foxirom_active_recents_app`, and SystemUI connects to the new one. After too many failures, another tap on the launcher
in the settings tries it again, and so does an update of the launcher or a restart.

It isn't shown if it isn't made for this version of Android. The SDK of the ROM has to be in the range of
`xyz.paphonb.quickstepswitcher.minSdk` and `maxSdk` (meta-data of the application). Both are optional: without `maxSdk`,
its `targetSdkVersion` is the limit.

### Lawnchair

It only handles the recent apps if the string `config_recentsComponentName` of Android has its own name. Every version
has an overlay for that in `packages/overlays/RecentsLawnchairOverlay` (frameworks/base), named
`com.android.overlay.recents.` + package name. The overlays always stay disabled: the overlay manager only gives it to
the selected app itself. The rest of the system still sees Pounce there, which it needs to take over if Lawnchair fails.
Another launcher with this check needs its own overlay and a line in `RecentsApps.java`.

As a normal launcher it gets no extra permissions.

### Pixel Launcher

It has to be made for the same release of Android as this ROM, also if the version is the same (17, 907):
it contains the numbers of private resources, and Google's builds have different ones. `google-resource-ids-1.txt` in
`frameworks/base/core/res` gives the resources of the ROM the numbers of the right one. A wrong one crashes at the start.

It also works as a normal launcher while another one is the recents app. For that it always gets the permissions in
`LAUNCHER_PERMISSIONS` of `RecentsApps.java`, but it can't watch touches or read the screen.

# Root

Root is a permission, off for every app until the user allows it. The first `su` of an app shows the normal dialog of
Android, and it can be changed in the settings of the app like other permissions. For adb this is the app Shell
(`com.android.shell`). `pm grant` and `adb install -g` can't give it. Only an admin user can allow it.

`su` changes to an SELinux domain of its own, the only one which can use the socket of `foxirom_sud`. This daemon asks
`RootService` in system_server, and runs the command. The code is in `vendor/lineage/su`. Commands run in the domain
`su`, the only permissive one. Everything else stays enforcing.

`init` starts the daemon with `foxirom_sud --check`. If there is a `/system/bin/su` at boot, there is another root
solution. Then the daemon doesn't start, and no app gets the group for `/system/xbin`. The daemon isn't a service of
`init`: apps can see their names, but `init` would also start it again after a crash.

Apps can only look into `/system/xbin` if `android.permission.ACCESS_SUPERUSER` is in their manifest, also before the
user allows root. Only these apps and the ones of the system can see that this permission exists, or `FAKE_SIGNATURE` if
something defines it. Play services and the Play Store never can. It's defined in `HiddenPermissions.kt` and nowhere
else, because apps can read the files of the system.

Many apps use root, but don't have this permission in their manifest. `vendor/lineage/appfixes/foxirom-appfixes.xml` is
the list of the ones which get it anyway.

`/product/etc/private` is for files which other apps shouldn't read. Only the system and the same apps can open it.

# FoxiROM

LineageOS + patches, `lineage-24.0`. Default target: the emulator (`sdk_phone_x86_64`), kernel 6.12.
Every other device of LineageOS can be built too, as long as `patches/kernel` has patches for its kernel version.
That it builds doesn't mean that somebody tested it: the tested ones are in `supported-devices.txt`.

## Where a patch goes

The folder of a patch is the path of the repository it applies to.

| Folder | Applied to | When |
|---|---|---|
| `patches/rom/<repository>/` | `lineage/<repository>` | always |
| `patches/device/<device>/<repository>/` | `lineage/<repository>`, after `rom` | only that device |
| `patches/kernel/<version>/common/` | core kernel | every device with that kernel version |
| `patches/kernel/<version>/<source>/<repository>/` | other repositories of that kernel tree | Pixels with that kernel source (`/` written as `_`) |

Examples: `patches/rom/frameworks/base/0001-x.patch`, `patches/kernel/6.1/common/0001-y.patch`,
`patches/kernel/6.1/google_gs-6.1/private/google-modules/0001-z.patch`.

## Own apps

Every folder in `foxirom/` is an app of FoxiROM with its source code. `make-source.sh` copies them to
`lineage/vendor/foxirom/apps/`, so change them here. A new app needs its own folder and a line in `foxirom/foxirom.mk`.

## Use

    ./make-source.sh                 # download what changed upstream, then apply the patches
    ./make-keys.sh                   # once, and when make-release.sh asks for it: create missing private keys
    UPDATE=0 ./make-source.sh        # only re-apply the patches, works offline
    ./make-release.sh --kernel-only  # test the kernel first
    ./make-release.sh                # kernel + ROM, result in out/
    ./make-source.sh --update-translations  # sometimes: also search translations for texts which are only in English
    ./make-source.sh --all-kernels   # for work on the kernel patches: also get and patch the kernels of all devices
    ./update-microg.sh               # sometimes: use the newest microG (115 MB)
    ./update-apex-keys.sh            # rarely: get the keys of Google's APEXes from a Pixel update (150 MB)

New patch: edit the files in `lineage/`, then `./make-patch.sh rom frameworks/base my-change`.

## Documentation of the ROM

- [Optional apps](docs/optional-apps.md): apps which the user can install and uninstall, microG, apps from the internet
- [Search in the app drawer](docs/search.md)
- [Root](docs/root.md)
- [Default apps](docs/default-apps.md): roles, the recents app, the Pixel Launcher
- [Memory](docs/memory.md): apps which don't start at boot, the Privacy Sandbox
- [Common libraries](docs/common-libraries.md): one APK with AndroidX, Compose, Material and Kotlin for the apps of the system
- [Google's APEX modules](docs/google-apex.md): what changes if they replace the ones of the ROM

## Translations

Many texts are only in English, mostly in smaller languages. `make-source.sh` fills these gaps from `translations/`, and
never changes a translation which the ROM already has.

- `own/<language>.xml`: our own translations, always used first.
- `rules.toml`: which translations are used for the rest, and where they come from (the ROM itself, GrapheneOS, Lawnchair, microG).
- `generated/<language>.xml`: the result of `./make-source.sh --update-translations`, with the origin of each text. Don't
  edit it. It isn't in git: `make-source.sh` makes it if it's missing.

If the English text changed since then, its translation is not used anymore until the next
`./make-source.sh --update-translations`. After a change in `rules.toml` you need that too.

## Other devices

    ./list-devices.sh                # all devices of LineageOS with their codenames
    ./list-devices.sh pixel          # only those with "pixel" in the name
    ./list-devices.sh supported      # only those which somebody tested
    export DEVICE=tegu               # Pixel 9a, make-source.sh and make-release.sh both need it

LineageOS says which repositories and which kernel a device needs. The proprietary files come from a third party,
[TheMuppets](https://github.com/TheMuppets). `make-source.sh` stops if there are no patches for the kernel version of the
device. To test it without them: `ALLOW_UNPATCHED_KERNEL=1 ./make-source.sh`.

## All kernels

`./make-source.sh --all-kernels` also downloads the core kernel of every device of LineageOS to `kernels/<version>/<name>` and
applies the patches from `patches/kernel/<version>/common`. So you can see if they fit everywhere. A kernel which doesn't work
doesn't stop the others: you get a list at the end, with the reasons in `build/all-kernels/<name>.log`.

    ./make-source.sh --all-kernels=6.1      # only one version
    ./make-source.sh --all-kernels=samsung  # only those with "samsung" in the name

- There are about 80, with 1.5 to 2 GB each. Devices with the same source share one.
- It is only for reading, comparing and testing patches. `make-release.sh` doesn't use this folder, and the modules of the
  manufacturers aren't there.
- `UPDATE=0` works here too. To get rid of a kernel, delete its folder.

## Emulator (AVD)

    unset DEVICE                     # it is the default
    ./make-source.sh && ./make-release.sh
    ./update-emulator.sh             # close the emulator first, then start it with Cold Boot Now

`update-emulator.sh` unpacks the newest build into `<Android SDK>/system-images/android-37/lineage/`. The first time,
create a virtual device with that image in Android Studio.

Uses kernel 6.12: patches in `kernel/6.12/common` replace the prebuilt kernel by one compiled from source.

## Good to know

- `scripts/` has the parts which you don't run yourself. The settings are in `conf.sh`.
- The FoxiROM version in the settings is `PROJECT_VERSION` of `conf.sh`, the build date, and the id of the patches (the
  `patchset` of `make-source.sh`). So a phone says exactly which patches it has.
- The private keys are in `~/.android-keys/FoxiROM` (`KEYS_DIR`), without a password. Back them up, never share them:
  the recovery and the updater refuse an update signed with other keys.
- Dirty flash: a new build keeps the data, also when the ROM's keys changed. Not possible: an older security patch
  level or Android version than the one the data was used with.
- The system partitions are read-only by design: EROFS (smallest) where the device uses it, else ext4 with shared blocks.
  addon.d is removed too, so GApps can't be installed into them.
- Each patch becomes one commit in its repository, so `git log` and `git diff` there show only what you expect.
- `make-source.sh` stops when a patched repository has edits which aren't in `patches/`.
- Patches in `kernel/6.1/common` switch the Pixel kernel from Google's prebuilt GKI to one compiled from source.
- Patches for a new device belong into `rom` or `kernel/<version>/common` whenever that is possible, `device` is for the rest.
- The repositories of all devices which you built stay in `lineage/`, so changing `DEVICE` doesn't download them again.
  To delete those of a device, delete its files in `build/known-devices/` and run `make-source.sh`.
- The last kernel of each device is kept in `build/kernels/`, and only built again when its source changed.

# Common libraries

`/system/framework/org.foxirom.common.apk` has one copy of the libraries which most apps of the system use: Kotlin,
AndroidX, Compose, Material, Guava, Protobuf (lite), Lottie, setupdesign, SystemUISharedLib and the icon loader and displaylib of Quickstep. Without it, every app has its own copy of their code and resources. It's built from
`foxirom/common/`.

It uses what Android already has for shared libraries and split APKs. It's a `<library>` in `etc/permissions`, and an app
which uses it has a `<uses-library>` in its manifest. Android then adds its code and resources to the app, also if another
app opens it with `createPackageContext()`.

## Use it for an app

Add the name of the `android_app` to the list in `foxirom/common/common.mk`. It doesn't need a patch, and names which a
device doesn't have are ignored.

The build then leaves out every library which the common APK has too. ninja builds the common APK first, and only again if
one of its files changed.

- Not for apps in an APEX, or apps which get updates without the ROM: both have to work with another version of it.
- Not for apps with a lower `min_sdk_version` than 24, their code expects other interfaces.
- "is a shared resource too": the app and a library have a resource with the same name. The app uses its own one, but the
  code of the library doesn't see it. If both are the same, or if only the app uses it, add it to `resource_overrides` in
  `common.mk`. If the app wants to change the look of the library with it, leave the app out.
- If a module of the app only has a copy of the resources, add it to `skipped_resources`.

A single app can also have `shared_library_apk: "org.foxirom.common"` in its Android.bp.

### What can go wrong

The app and the libraries have different class loaders. The one of the app knows both, the one of the libraries only knows
the libraries.

- Package-private methods and classes don't work between them, also if the package has the same name.
- `Class.forName(name)` in a library doesn't find classes of the app. AndroidX Startup does that, so `src/` has another
  version of its `AppInitializer`. For Parcel (the saved state of an app), frameworks/base has a fallback.
- `getIdentifier()` with the package of the app also finds the resources of the libraries, that's in frameworks/base too.

## Which libraries are in it

Libraries stay in the apps if

- apps replace their resources on purpose (Preference, Slices, Media), because that no longer works
- they look for classes of the app with their own class loader (Navigation, AppSearch, WorkManager)
- hardly any app uses them.

SystemUISharedLib brings everything it needs, like the animations of SystemUI and the shared part of WM Shell. They are part
of the ROM and change more often than the others, and a change builds the common APK and all apps with it again.

If two apps have different versions of a class, all of them get the one in the common APK. That's only fine if it can do
everything the others can. Most of the time the same source code is just compiled with other options: use the same ones then.

A library which comes in through a `java_library` only brings its classes. If it has resources too, list it in
`foxirom/common/Android.bp`. R8 stops with "Missing class ...R$string" otherwise.

## R8

The apps only use about a fifth of the classes. During the build, every app in the list of `common.mk` writes down which
ones it uses: in its code, signatures, strings, layouts and manifest (`out/soong/shared_library_apk/<app>.txt`). R8 keeps
everything public or protected of these classes and their superclasses, with the same names, parameters and modifiers. The
rest is only there if the libraries need it themselves. Less unused code also means less RAM: it isn't loaded together with
the code next to it.

- All apps in the list are compiled before R8 runs for the common APK. It only runs again if an app uses other classes.
- If an app puts the name of a class together at runtime, the build can't see that. Add a rule to `foxirom/common/r8.flags`.
- Don't add `allowoptimization` to such a rule: R8 would make methods final which apps override.
- These rules are only for the common APK, apps don't get them.

All checks of `SDK_INT` are decided during the build, the number comes from `RELEASE_PLATFORM_SDK_VERSION`.

Stack traces show `go/retraceme` instead of the file name for code in the common APK. Retrace, a part of R8, gets the names
and lines back from a saved logcat. Run it in `lineage/`:

    prebuilts/jdk/jdk25/linux-x86/bin/java -cp prebuilts/r8/r8.jar com.android.tools.r8.retrace.Retrace \
        out/soong/.intermediates/vendor/foxirom/apps/common/org.foxirom.common/android_common/proguard_dictionary logcat.txt

The mapping file (`proguard_dictionary`) has to be from the same build as the ROM on the device.

## Overlays

Overlays of the ROM for the libraries (`vendor/lineage/overlay/...`) are compiled into the common APK. A runtime overlay
wouldn't work, because it isn't an installed app. For the same reason an overlay for an app can't change a resource which
is in the common APK.

## Zygote

The Zygote loads the APK and the classes in `foxirom/common/preloaded-classes` at boot, so all apps share this memory. The
list has the classes which SystemUI and at least one of the launcher or Settings load. "preloaded ... classes of the common
library" in the log shows how many were found. Classes which no longer exist after an update are skipped.

Many of them are initialized there too. Otherwise every app which uses them writes that into the class, and gets its own copy
of the page and of the objects in its static fields. But the libraries expect to be in an app, so only code which always
does the same may run in the Zygote. `preloaded_classes.py` reads the code during the build and marks classes with "+"

1. if they have no static initializer
2. if it only uses constants, also the ones in `Build` and `Build.VERSION`
3. if everything else it uses is fine too. Most objects, companions and enums of Kotlin are like that.

Classes of 2 and 3 only get it if they are in `foxirom/common/systemui-initialized-classes` too, the classes which SystemUI
initializes itself while it runs. Otherwise the Zygote would run code and keep objects which maybe no app needs.

`ALLOWED` in the script has the methods of Java and Android which may run. With `--why` it prints the reason for the other
classes. The ones with "+" are loaded first, so they are next to each other in the memory: one other class on a page is
enough to copy it.

# Optional apps

The user can install and uninstall some apps of the ROM, in the setup wizard and in Settings > Apps > Optional apps.
`vendor/lineage/components/foxirom-components.xml` is the list of the system apps, and says which are installed by
default. A dirty flash never uninstalls an app.

All apps of the ROM in the app drawer are optional, except two: Settings, and Files, because it is also the file picker of
Android. Without it, other apps can't open or save files.

Phone and Messaging can only be uninstalled while another app is the default one for calls or messages. If that app is
gone, the one of the ROM is installed again (`DefaultAppsService` in frameworks/base). Without it nobody would see
incoming calls, and text messages would be lost. This also counts for `pm uninstall`.

"Protect the phone and messaging apps" in the developer options turns this off. When it's turned on again, a missing app
comes back.

The home screen adapts to it: each `<resolve>` in `packages/apps/Launcher3/res/xml/default_workspace_*.xml` is a slot for
a kind of app, as an icon (`<favorite>`) or a widget (`<appwidget>`). It stays empty until an app that fits is installed,
and takes another one if that app is uninstalled. If the user removes the icon or widget, the slot is gone.

## microG

The ROM contains the original apps of [microG](https://microg.org), a free replacement for Google Play services. They
aren't installed by default, but are in the list of optional apps. `microg/release.txt` has the version.
`BUNDLE_MICROG=0` for both `make-source.sh` and `make-release.sh` makes a ROM without them. Then they are downloaded
from microG's repository if the user wants them.

## Apps from the internet

`foxirom/appsource/foxirom-apps.xml` is the list of the optional apps which aren't in the ROM: where each one comes from (Google
Play, F-Droid, IzzyOnDroid, GitHub, microG, CleanAPK), and the signature it must have. Another signature is never installed. The phone
downloads the icons from the same place, if the user turns that on. The optional `icon` (a PNG as base64) is shown until
then. If an app can't be downloaded, the user can choose a file instead (APK, APKS, APKM or XAPK), which needs the same
signature.

The app in `foxirom/appsource/` downloads them, without any special permission. The setup wizard checks and installs them. It asks
Cloudflare for the addresses of the servers (DNS over HTTPS), and the DNS of the network only if that doesn't work.
`DOWNLOAD_APPS=0` for both scripts makes a ROM without this.

`appsource/` is GPL-3.0-or-later, because of the library [gplayapi](https://gitlab.com/AuroraOSS/gplayapi). It uses Google
Play without an account, which is not an official way: Google can change or block it at any time. Google offers some apps
only for certain devices. For these it describes the device as the official emulator of the Android SDK.

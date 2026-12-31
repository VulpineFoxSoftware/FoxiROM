# FoxiROM config

_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Project identity
PROJECT_NAME="FoxiROM"

# FoxiROM version, without spaces. Shown in the settings with the build date and the id of the patches. It is also in the
# LineageOS version, so in the name of the zip and in the statistics for LineageOS (if the user turns them on):
# lineage-24.0-<date>-UNOFFICIAL-FoxiROM-<version>-<device>.zip
PROJECT_VERSION="${PROJECT_VERSION:-0.1}"

# Upstream manifest & branch
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/LineageOS/android.git}"
LINEAGE_BRANCH="${LINEAGE_BRANCH:-lineage-24.0}"

# Device to build: the emulator, or any device of LineageOS (./list-devices.sh)
DEVICE="${DEVICE:-sdk_phone_x86_64}"

# 1 = no history, saves a lot of disk. Set SYNC_DEPTH="" for full history.
SYNC_DEPTH="${SYNC_DEPTH-1}"
SYNC_JOBS="${SYNC_JOBS:-8}"
CHECK_JOBS="${CHECK_JOBS:-32}"
# 3 of 4 threads, so the PC stays usable. Android limits its most memory hungry steps by itself.
BUILD_JOBS="${BUILD_JOBS:-${MAX_JOBS:-$(($(nproc) * 3 / 4))}}"
# How many of the memory hungry steps (R8, metalava) at once, up to about 5 GB each. Android's own limit
# with 32 GB of RAM is 2, then most of the build waits for them.
HIGHMEM_JOBS="${HIGHMEM_JOBS:-3}"

# 0 = stay on the upstream version we have, works offline
UPDATE="${UPDATE:-1}"

# 1 = build a device although patches/ has nothing for its kernel version. Only for tests: the protection which
# these patches add is missing then.
ALLOW_UNPATCHED_KERNEL="${ALLOW_UNPATCHED_KERNEL:-0}"

# 0 = a ROM without microG. It is never installed by default, but needs about 115 MB in the image.
BUNDLE_MICROG="${BUNDLE_MICROG:-1}"

# 0 = the optional apps can't be downloaded from the internet, like the ones by Google
DOWNLOAD_APPS="${DOWNLOAD_APPS:-1}"

# 1 = throw away uncommitted edits and own commits in patched repositories
DISCARD_CHANGES="${DISCARD_CHANGES:-0}"

# Private keys of the ROM, made by make-keys.sh. Must be outside of the project. They have no password.
KEYS_DIR="${KEYS_DIR:-$HOME/.android-keys/$PROJECT_NAME}"

# The only device which is not described by LineageOS, see scripts/emulator.sh
_emulator="sdk_phone_x86_64"

# Directory layout
_rom="$_root/lineage"
_scripts="$_root/scripts"
_patch_dir="$_root/patches"
_translations="$_root/translations"
_microg="$_root/microg"
_apps="$_root/foxirom"
_build="$_root/build"
_out_dir="$_root/out"

# State written by make-source.sh
_patched_list="$_build/patched-repos"
_known_dir="$_build/known-devices"
_manifest="$_build/foxirom.xml"
_source_stamp="$_build/source.stamp"
_sync_stamp="$_build/synced"
_times_list="$_build/patched-times"
_patch_log="$_build/patch.log"

# Always user, for every device. Not configurable on purpose: eng and userdebug weaken the security of Android.
BUILD_VARIANT="user"

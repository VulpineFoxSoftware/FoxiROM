#!/usr/bin/env bash
# Unpacks the newest emulator build from out/ into the Android SDK. The data of the virtual device stays.
# Usage: ./update-emulator.sh, with ANDROID_HOME if the SDK is not in ~/Android/Sdk
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

_sdk="${ANDROID_HOME:-$HOME/Android/Sdk}"
_images="${EMULATOR_IMAGE_DIR:-$_sdk/system-images/android-37/lineage}"
[ -d "$_sdk" ] || _die "No Android SDK in $_sdk — set ANDROID_HOME to its folder."

# The names end with the date and the device, so the last one is the newest
_newest="$(find "$_out_dir" -mindepth 1 -maxdepth 1 -type d -name "$PROJECT_NAME-*-$_emulator" | sort | tail -n 1)"
_zip="$_newest/sdk-repo-linux-system-images.zip"
[ -f "$_zip" ] || _die "No emulator build in $_out_dir — run ./make-release.sh first."

# It reads the image all the time, replacing it now would crash Android or damage its data
_running=""
for _process in /proc/[0-9]*; do
  # Only the one of the Android SDK, not other virtual machines. It can still run without a window, if it hangs.
  [[ "$(readlink "$_process/exe" 2>/dev/null)" != */emulator/qemu/*/qemu-system-* ]] || _running+=" ${_process#/proc/}"
done
if [ -n "$_running" ]; then
  # shellcheck disable=SC2086
  ps -o pid,stat,lstart,args -ww -p "$(echo $_running | tr ' ' ',')"
  _die "The emulator is still running — close it first. If it has no window anymore, it hangs: kill$_running"
fi

_info "Checking $(basename "$_newest")"
(cd "$_newest" && sha256sum --check --status SHA256SUMS) || _die "$_zip is damaged — run ./make-release.sh again."

[ -d "$_images/x86_64" ] || echo "There is no image yet in $_images: create a virtual device with it afterwards."
_info "Unpacking to $_images"
mkdir -p "$_images" && unzip -oq "$_zip" -d "$_images" || _die "Could not unpack it, the image is incomplete now!"

_info "Installed the build from $(sed -n 's/^ro\.build\.date=//p' "$_images/x86_64/build.prop")"
echo "Start it with Cold Boot Now (Device Manager in Android Studio)."

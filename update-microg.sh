#!/usr/bin/env bash
# Finds the newest microG release and writes it to microg/release.txt. Then make-source.sh puts it into the ROM.
# Usage: ./update-microg.sh (downloads about 115 MB if there is a new one)
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

# The key of microG, the same one as REAL_SIGNATURE in MicrogUtils of the ROM
_key="9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165"
_java="$_rom/prebuilts/jdk/jdk21/linux-x86/bin/java"
_apksigner="$_rom/prebuilts/sdk/tools/linux/lib/apksigner.jar"
[ -f "$_apksigner" ] || _die "Run ./make-source.sh first."

_release="$(curl -sfL https://api.github.com/repos/microg/GmsCore/releases/latest | python3 -c '
import json, re, sys
release = json.load(sys.stdin)
print("# microG", release["tag_name"], "made by update-microg.sh: <package> <SHA-256> <URL>")
for package in "com.google.android.gms", "com.android.vending":
    # Not the ones for Huawei (-hw)
    asset, = [asset for asset in release["assets"] if re.fullmatch(re.escape(package) + r"-\d+\.apk", asset["name"])]
    print(package, asset["digest"].removeprefix("sha256:"), asset["browser_download_url"])
')" || _die "Can't find the newest release of microG!"
if [ "$_release" = "$(cat "$_microg/release.txt" 2>/dev/null)" ]; then
  _info "Nothing new"
  exit 0
fi

while read -r _package _hash _url; do
  [ "$_package" != "#" ] || continue
  _download "$_url" "$_hash" "$_build/microg/$_package.apk"
  "$_java" -jar "$_apksigner" verify --print-certs "$_build/microg/$_package.apk" |
    grep -qx "Signer #1 certificate SHA-256 digest: $_key" || _die "$_package is not signed by microG!"
done <<< "$_release"
echo "$_release" > "$_microg/release.txt" || exit 1
head -n 1 <<< "$_release"
echo "Run ./make-source.sh to put it into the ROM."

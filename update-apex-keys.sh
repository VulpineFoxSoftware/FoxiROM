#!/usr/bin/env bash
# Writes the patch with the keys of Google's APEXes, from the newest Pixel update which LineageOS knows.
# Needed when Google adds an APEX, for example in a new Android version. Usage: ./update-apex-keys.sh [Pixel codename]
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

_patch="$_patch_dir/rom/vendor/lineage/0011-Add-Google-s-APEX-keys.patch"
_vars="$_rom/vendor/lineage/vars/${1:-tegu}"
[ -f "$_vars" ] || _die "Missing $_vars — run ./make-source.sh first, or use the codename of another Pixel."
_url="$(sed -n 's/^readonly ota_url="\(.*\)"$/\1/p' "$_vars")"
[[ "$_url" == https://dl.google.com/* ]] || _die "No update from Google in $_vars"

_info "Reading $(basename "$_url")"
_keys="$(python3 "$_scripts/google-apex-keys.py" "$_url")" || _die "Could not read the keys!"

# Google never changes a key, phones would refuse the update. So a changed one is an error or an attack.
_old="$(sed -n 's/^+\(com\.\)/\1/p' "$_patch" 2>/dev/null)"
# The certificate after the hashes is not compared, older patches don't have it.
_changed="$(awk '{key = $2 " " $3 " " $4} NR == FNR {old[$1] = key; next} ($1 in old) && old[$1] != key {print "  " $1}' \
  <(echo "$_old") <(echo "$_keys"))"
[ -z "$_changed" ] || _die "These APEXes have another key or package name than before:\n$_changed\nNothing was changed. If that is right, delete $_patch and run this again."

# Keep the APEXes which only other Pixels have
_keys="$(printf '%s\n' "$_keys" "$_old" | grep . | LC_ALL=C sort -s -u -k 1,1)"
if [ "$_keys" = "$_old" ]; then
  _info "Nothing new"
  exit 0
fi
_count="$(wc -l <<< "$_keys")"
{
  cat <<EOF
Subject: [PATCH] Add Google's APEX keys

Only hashes and the public certificates, made by update-apex-keys.sh.
---
diff --git a/google-names/google-apex-keys.txt b/google-names/google-apex-keys.txt
--- a/google-names/google-apex-keys.txt
+++ b/google-names/google-apex-keys.txt
@@ -1,2 +1,$((_count + 2)) @@
 # Google's APEXes which can replace the ones of the ROM, if the user allows it in the developer options.
-# <APEX name> <package name> <SHA-256 of the public key> <SHA-256 of the certificate>
+# <APEX name> <package name> <SHA-256 of the public key> <SHA-256 of the certificate> <certificate in Base64>
EOF
  while IFS= read -r _line; do echo "+$_line"; done <<< "$_keys"
} > "$_patch" || exit 1
LC_ALL=C comm -13 <(cut -d " " -f 1 <<< "$_old") <(cut -d " " -f 1 <<< "$_keys") | sed 's/^/New: /'
_info "$_count keys in ${_patch#"$_root"/}"
echo "Run ./make-source.sh before building."

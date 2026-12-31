#!/usr/bin/env bash
# Creates the private keys of the ROM in KEYS_DIR. Never replaces a key: run it again after an
# upstream update to add what is new. Usage: ./make-keys.sh [--check]
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

_check=0
case "${1:-}" in
  "") ;;
  --check) _check=1 ;;
  *) _die "Unknown option: $1" ;;
esac

case "$(realpath -m "$KEYS_DIR")/" in
  "$(realpath "$_root")"/*) _die "KEYS_DIR must be outside of the project: $KEYS_DIR" ;;
esac
[ -d "$_rom/build/soong" ] || _die "No source yet — run ./make-source.sh first."

# Prints "<kind> <name>" for all keys. The names of the modules (APEX) come from the source, without tests.
_list_keys() {
  local _name
  # Known by Android's build system. releasekey signs everything which has no other key, and the updates.
  for _name in releasekey platform shared media networkstack nfc bluetooth sdk_sandbox; do
    echo "cert $_name"
  done
  echo "avb avb"
  (cd "$_rom" && grep -rHoE --include=Android.bp '^ *(certificate|public_key): *"[^":]+"' \
    art build/make/target/product/security device external frameworks hardware packages system vendor 2>/dev/null) |
    grep -vE '^[^:]*/(tests?|testing|testdata|sdv|samples?)/|shim' |
    sed -nE -e 's/.*certificate: *"([^"]*\/)?(com\.[^"\/]+)"$/cert \2/p' -e 's/.*public_key: *"(com\.[^"\/]+)"$/apex \1/p'
}

_subject="/CN=$PROJECT_NAME"

# The private key never exists without its other half: both are renamed at the end.
# RSA with 4096 bits, the strongest that the recovery and update_engine accept. Neither knows post-quantum keys.
_make_cert() {
  local _name="$1"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$_tmp/$_name.key" 2>/dev/null &&
    openssl req -new -x509 -sha256 -key "$_tmp/$_name.key" -days 10000 -subj "$_subject $_name" -out "$_tmp/$_name.x509.pem" &&
    openssl pkcs8 -topk8 -nocrypt -outform DER -in "$_tmp/$_name.key" -out "$_tmp/$_name.pk8" &&
    mv "$_tmp/$_name.x509.pem" "$KEYS_DIR/" && mv "$_tmp/$_name.pk8" "$KEYS_DIR/"
}

# For the file system inside of an APEX: <name>.pem and its public half. $1 = file name of the public half
_make_apex() {
  local _name="${1%.*}"
  openssl genrsa -out "$_tmp/$_name.pem" 4096 2>/dev/null &&
    python3 "$_rom/external/avb/avbtool.py" extract_public_key --key "$_tmp/$_name.pem" --output "$_tmp/$1" &&
    mv "$_tmp/$_name.pem" "$KEYS_DIR/" && mv "$_tmp/$1" "$KEYS_DIR/"
}

_missing=()
while read -r _kind _name; do
  case "$_kind" in
    cert) [ -f "$KEYS_DIR/$_name.pk8" ] && [ -f "$KEYS_DIR/$_name.x509.pem" ] && continue ;;
    apex) [ -f "$KEYS_DIR/${_name%.*}.pem" ] && [ -f "$KEYS_DIR/$_name" ] && continue ;;
    avb)  [ -f "$KEYS_DIR/avb.pem" ] && continue ;;
  esac
  _missing+=("$_kind $_name")
done < <(_list_keys | sort -u)

if [ "$_check" = "1" ]; then
  [ "${#_missing[@]}" = "0" ] && [ -f "$KEYS_DIR/keys.mk" ] && exit 0
  printf '  %s\n' "${_missing[@]}"
  _die "${#_missing[@]} keys are missing in $KEYS_DIR — run ./make-keys.sh."
fi

umask 077
mkdir -p "$KEYS_DIR" || exit 1
chmod 700 "$KEYS_DIR"
_tmp="$(mktemp -d "$KEYS_DIR/.new.XXXXXX")" || exit 1
trap 'rm -rf "$_tmp"' EXIT

if [ "${#_missing[@]}" != "0" ]; then
  _info "Creating ${#_missing[@]} keys in $KEYS_DIR"
  export _tmp _subject _rom KEYS_DIR
  export -f _make_cert _make_apex
  printf '%s\n' "${_missing[@]}" | xargs -P "$(nproc)" -L 1 bash -c '
    case "$1" in
      cert) _make_cert "$2" ;;
      apex) _make_apex "$2" ;;
      avb)  openssl genrsa -out "$_tmp/avb.pem" 4096 2>/dev/null && mv "$_tmp/avb.pem" "$KEYS_DIR/" ;;
    esac || { echo "Could not create $2" >&2; exit 1; }' _ || _die "Some keys are missing, nothing was replaced. Run it again."
fi

# Android's SELinux policy looks for "testkey" next to the default key
ln -sfn releasekey.x509.pem "$KEYS_DIR/testkey.x509.pem"
ln -sfn releasekey.pk8 "$KEYS_DIR/testkey.pk8"
# Read by vendor/lineage/config/common.mk
echo 'PRODUCT_DEFAULT_DEV_CERTIFICATE := vendor/lineage-priv/keys/releasekey' > "$KEYS_DIR/keys.mk"

_info "All keys exist. Make a backup of $KEYS_DIR: without them the recovery and the updater refuse your updates."

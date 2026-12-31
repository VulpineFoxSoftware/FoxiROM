#!/usr/bin/env bash
# Searches translations for the texts which the ROM only has in English, and writes them to translations/generated.
# The rules for that are in translations/rules.toml. Then make-source.sh adds them to the ROM.
# Usage: ./update-translation.sh, or UPDATE=0 ./update-translation.sh to work offline
# Both in one step: ./make-source.sh --update-translations
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

# Our patches also have texts, so they have to be applied
IN_MAKE_SOURCE="${IN_MAKE_SOURCE:-0}" # Set by make-source.sh, it has just applied them
[ "$IN_MAKE_SOURCE" = "1" ] || [ -f "$_source_stamp" ] || _die "Run ./make-source.sh first."
_sources="$_build/translations"
_list="$(python3 "$_scripts/translations.py" sources "$_translations")" || exit 1

while read -r _name _url; do
  _source="$_sources/$_name"
  # For example GrapheneOS/platform_frameworks_base
  _project="${_url#*://*/}"
  _project="${_project%.git}"
  [ "$(git -C "$_source" config remote.origin.url 2>/dev/null)" = "$_url" ] || rm -rf "$_source"
  if [ ! -d "$_source/.git" ]; then
    _info "Downloading the texts from $_project"
    git clone -q --depth 1 --filter=blob:none --no-checkout "$_url" "$_source" &&
      git -C "$_source" sparse-checkout set --no-cone '**/res/values/*.xml' '**/res/values-*/*.xml' &&
      git -C "$_source" checkout -q || { rm -rf "$_source"; _die "Can't download $_url"; }
  elif [ "$UPDATE" = "1" ]; then
    _info "Updating the texts from $_project"
    git -C "$_source" fetch -q --depth 1 origin HEAD && git -C "$_source" reset -q --hard FETCH_HEAD ||
      _die "Can't update $_url (to work offline: UPDATE=0 ./update-translation.sh)"
  fi
done <<< "$_list"

_info "Searching translations"
python3 "$_scripts/translations.py" collect "$_rom" "$_translations" "$_sources" || _die "Nothing was changed."
[ "$IN_MAKE_SOURCE" = "1" ] || echo "Run ./make-source.sh to add them to the ROM."

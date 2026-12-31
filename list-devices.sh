#!/usr/bin/env bash
# Shows the devices which LineageOS builds from our branch.
# Usage: ./list-devices.sh [part of a name, codename, kernel version or status]
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"

exec python3 "$_scripts/lineage-devices.py" list "$LINEAGE_BRANCH" "$_rom" "$_patch_dir" "$_root/supported-devices.txt" "$*"

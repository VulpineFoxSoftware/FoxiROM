#!/usr/bin/env bash
# Saves the uncommitted edits of one repository as its next patch.
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"
_load_device

if [ $# -ne 3 ]; then
  echo "Usage: $0 rom    <repository path> <name>   for every device"
  echo "       $0 device <repository path> <name>   only for $DEVICE"
  echo "       $0 kernel common            <name>   core kernel, every device with kernel $KERNEL_VERSION"
  echo "       $0 kernel <repository path> <name>   other repository of $KERNEL_SOURCE"
  exit 1
fi

_path="${2%/}"
case "$1:$_path" in
  rom:*)         _dir="$_patch_dir/rom/$_path";            _repo="$_rom/$_path" ;;
  device:*)      _dir="$_patch_dir/device/$DEVICE/$_path"; _repo="$_rom/$_path" ;;
  kernel:common) _dir="$_patch_dir/kernel/$KERNEL_VERSION/common"; _repo="$_kernel_tree/$KERNEL_COMMON" ;;
  kernel:*)      _dir="$_patch_dir/kernel/$KERNEL_VERSION/${KERNEL_SOURCE//\//_}/$_path"; _repo="$_kernel_tree/$_path" ;;
  *) _die "Unknown kind '$1'" ;;
esac
[ -e "$_repo/.git" ] || _die "$_repo is not a repository"

git -C "$_repo" add -A || exit 1
git -C "$_repo" diff --cached --quiet && _die "No uncommitted edits in $_repo"

_last="$(find "$_dir" -maxdepth 1 -name '[0-9][0-9][0-9][0-9]-*.patch' 2>/dev/null | LC_ALL=C sort | tail -n 1)"
_number=1
[ -n "$_last" ] && _number=$((10#$(basename "$_last" | cut -c1-4) + 1))
_patch="$_dir/$(printf '%04d' "$_number")-$3.patch"

mkdir -p "$_dir" "$_build"
git -C "$_repo" diff --cached --binary --no-ext-diff --no-color --src-prefix=a/ --dst-prefix=b/ > "$_patch" || exit 1
git -C "$_repo" diff --cached --stat
_commit_staged "$_repo" "$(basename "$_patch")" || _die "Saved $_patch, but could not commit it in $_repo"

_info "Saved ${_patch#"$_root"/}"
echo "Run ./make-source.sh before building."

#!/usr/bin/env bash
# Downloads the source of the ROM and applies the patches.
# Usage: ./make-source.sh [--update-translations] [--all-kernels[=<version or part of a name>]]
#   --update-translations  also search new translations, like update-translation.sh. Always done if there are none yet.
#   --all-kernels          also download and patch the kernels of all devices, into kernels/. Needs a lot of space.
#                          Only some of them: --all-kernels=6.1 or --all-kernels=samsung
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"
# shellcheck source=scripts/all-kernels.sh
source "$_script_dir/scripts/all-kernels.sh"

_update_translations=0
_all_kernels=0
_kernel_filter=""
for _arg in "$@"; do
  case "$_arg" in
    --update-translations) _update_translations=1 ;;
    --all-kernels) _all_kernels=1 ;;
    --all-kernels=?*) _all_kernels=1 _kernel_filter="${_arg#*=}" ;;
    *) _die "Unknown option: $_arg (usage: ./make-source.sh [--update-translations] [--all-kernels[=<version or name>]])" ;;
  esac
done
# They aren't in git, so a new clone doesn't have them
compgen -G "$_translations/generated/*.xml" >/dev/null || _update_translations=1

for _tool in git git-lfs repo python3 curl unzip; do
  command -v "$_tool" >/dev/null 2>&1 || _die "Missing required host tool: $_tool"
done

mkdir -p "$_build" "$_rom"
: > "$_patch_log"
rm -f "$_source_stamp"

_info "Checking patched repos"
_check_patched_repos

_depth_args=()
[ -n "$SYNC_DEPTH" ] && _depth_args=(--depth="$SYNC_DEPTH")

# Is everything there which the last sync was for?
_is_synced() {
  [ -f "$_known_dir/$DEVICE.xml" ] && _write_manifest || return 1
  [[ "$(cat "$_sync_stamp" 2>/dev/null)" == "$(_sync_id "$_manifest") "* ]] || return 1
  _load_device
  [ "$KERNEL_KIND" != "workspace" ] || [ -f "$_sync_stamp-kernel-${KERNEL_SOURCE//\//_}" ]
}

if [ "$UPDATE" != "1" ] && _is_synced; then
  _info "Not updating (UPDATE=$UPDATE)"
else
  _info "Syncing $LINEAGE_BRANCH"
  cd "$_rom" || exit 1
  # Written again below. The old one may not fit to the new upstream manifest, then repo init would fail.
  rm -f .repo/local_manifests/foxirom.xml .repo/local_manifests/foxirom-*.xml
  repo init -u "$UPSTREAM_URL" -b "$LINEAGE_BRANCH" --git-lfs --no-clone-bundle "${_depth_args[@]}" </dev/null || exit 1
  _update_device || _die "Can't find out what $DEVICE needs!"
  _load_device
  _write_manifest || _die "Can't merge the manifests in $_known_dir"
  mkdir -p .repo/local_manifests
  cp "$_manifest" .repo/local_manifests/foxirom.xml || exit 1
  _sync_tree "$_sync_stamp" "$_manifest" || _die "repo sync failed!"

  if [ "$KERNEL_KIND" = "workspace" ]; then
    # Same tree and manifest as build_kernel in vendor/lineage/build/envsetup.sh. We sync it here because
    # build_kernel syncs and compiles in one go, without a moment to apply patches.
    _info "Syncing kernel $KERNEL_SOURCE"
    if [ ! -d "$_kernel_tree/.repo/repo" ]; then
      mkdir -p "$_kernel_tree/.repo"
      # Without its own copy, repo would find and use the .repo of the ROM
      cp -R "$_rom/.repo/repo" "$_kernel_tree/.repo/repo" || exit 1
      touch "$_kernel_tree/.out-dir"
    fi
    cd "$_kernel_tree" || exit 1
    repo init -u "${UPSTREAM_URL%/*}/android_kernel_${KERNEL_SOURCE//\//_}_manifest.git" -b "$LINEAGE_BRANCH" \
      "${_depth_args[@]}" </dev/null || exit 1
    # Now its manifest is there, which has the path of the core kernel
    _load_device
    [ -n "$KERNEL_COMMON" ] || _die "Can't find the core kernel in the kernel manifest."
    # LineageOS pins the core kernel to a tag. Follow the branch of that tag instead: Google adds security fixes
    # to it, and the interface for modules stays the same.
    _gki_branch="$(sed -n "s|.*path=\"$KERNEL_COMMON\".* revision=\"refs/tags/\(android[^\"]*\)_r[0-9]*\".*|\1|p" \
      .repo/manifests/default.xml)"
    mkdir -p .repo/local_manifests
    if [ -n "$_gki_branch" ]; then
      printf '<manifest>\n  <extend-project name="kernel/common" path="%s" revision="refs/heads/%s" />\n</manifest>\n' \
        "$KERNEL_COMMON" "$_gki_branch" > .repo/local_manifests/foxirom-gki.xml || exit 1
    elif grep -q "path=\"$KERNEL_COMMON\".* revision=\"android" .repo/manifests/default.xml; then
      # Already a branch, like for MediaTek devices
      echo '<manifest></manifest>' > .repo/local_manifests/foxirom-gki.xml || exit 1
    else
      _die "Can't find the version of $KERNEL_COMMON in the kernel manifest."
    fi
    # Devices with the same kernel source share it
    _sync_tree "$_sync_stamp-kernel-${KERNEL_SOURCE//\//_}" .repo/local_manifests/foxirom-gki.xml --force-sync ||
      _die "Kernel repo sync failed!"
  fi
fi

_check_kernel_version
_check_kernel_patched "$KERNEL_VERSION"

# Clean kernel output repositories of other devices, or of this device if it has no kernel patches
while IFS= read -r _krepo; do
  if [ "$_krepo" != "$KERNEL_OUTPUT_REPO" ] || ! _has_kernel_patches; then
    _clean_kernel_output_repo "$_krepo"
  fi
done < <(_all_kernel_output_repos)

# By default Pixel kernels don't compile the core kernel: they download Google's prebuilt one, and patches to it
# would do nothing. These flags change that. Other manufacturers don't have them.
if [ "$KERNEL_KIND" = "workspace" ] && [ -d "$_kernel_tree/private/devices/google" ]; then
  _bazelrc="$_kernel_tree/user.bazelrc"
  _marker="# Generated by $PROJECT_NAME make-source.sh"
  if [ -f "$_bazelrc" ] && ! grep -qxF "$_marker" "$_bazelrc"; then
    _die "$_bazelrc was not written by $PROJECT_NAME, not touching it."
  fi
  rm -f "$_bazelrc"
  if _has_kernel_patches; then
    printf '%s\nbuild %s\n' "$_marker" "--nouse_prebuilt_kernel --nouse_prebuilt_fips140" > "$_bazelrc" || exit 1
    echo "Core kernel: compiled from source (patched)"
  else
    echo "Core kernel: prebuilt (no patches in kernel/$KERNEL_VERSION/common)"
  fi
fi

_info "Applying $PROJECT_NAME patches"
_sync_patches || _die "Failed to apply patches! (details: $_patch_log)"
_print_unused_patches

_add_microg || _die "Failed to add microG!"
_add_apps || _die "Failed to add the apps from foxirom/!"

if [ "$_update_translations" = "1" ]; then
  # Now the texts of our patches are there too, and the result is added right below
  UPDATE="$UPDATE" IN_MAKE_SOURCE=1 "$_script_dir/update-translation.sh" || _die "Failed to update the translations!"
fi

_info "Adding translations"
python3 "$_scripts/translations.py" inject "$_rom" "$_translations" || _die "Failed to add the translations!"

# make-release.sh refuses to build without it
printf 'device=%s\npatchset=%s\n' "$DEVICE" "$(_patchset_id)" > "$_source_stamp"
_info "$_count patches applied for $DEVICE"

# Last, because the ROM doesn't need them
[ "$_all_kernels" = "0" ] || _make_all_kernels "$_kernel_filter"

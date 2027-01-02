#!/usr/bin/env bash
# Builds the kernel and the ROM. Usage: ./make-release.sh [--kernel-only]
set -uo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=conf.sh
source "$_script_dir/conf.sh"
# shellcheck source=scripts/lib.sh
source "$_script_dir/scripts/lib.sh"

_kernel_only=0
case "${1:-}" in
  "") ;;
  --kernel-only) _kernel_only=1 ;;
  *) _die "Unknown option: $1" ;;
esac
_load_device
[ "$_kernel_only" = "1" ] && [ "$KERNEL_KIND" != "workspace" ] && ! declare -F _device_kernel >/dev/null &&
  _die "$DEVICE has no separate kernel build"

# The tree must have exactly the patches which are in patches/ now
_current_patchset="$(_patchset_id)"
if [ "$(cat "$_source_stamp" 2>/dev/null)" != "$(printf 'device=%s\npatchset=%s' "$DEVICE" "$_current_patchset")" ]; then
  _die "The source doesn't match patches/ and $DEVICE — run ./make-source.sh."
fi

# Android's build system signs with the keys in vendor/lineage-priv/keys
DEVICE="$DEVICE" KEYS_DIR="$KEYS_DIR" bash "$_script_dir/make-keys.sh" --check || exit 1
[ "$(readlink "$_rom/vendor/lineage-priv/keys" 2>/dev/null)" = "$KEYS_DIR" ] ||
  { mkdir -p "$_rom/vendor/lineage-priv" && ln -sfn "$KEYS_DIR" "$_rom/vendor/lineage-priv/keys"; } || exit 1

# Read by vendor/lineage/config/version.mk
export TARGET_UNOFFICIAL_BUILD_ID="$PROJECT_NAME-$PROJECT_VERSION"
# Not an environment variable: each new value would start the whole build configuration again
_version_prop="$_rom/vendor/foxirom/version/product.prop"
mkdir -p "$(dirname "$_version_prop")" || exit 1
_version="ro.foxirom.version=$PROJECT_VERSION-$(date -u +%Y%m%d)-$_current_patchset"
[ "$(cat "$_version_prop" 2>/dev/null)" = "$_version" ] || echo "$_version" > "$_version_prop" || exit 1

# Skip checks which only compare the ABI and API with Google's reference files, they don't change the ROM.
# To check a patch which changes a public API: SKIP_ABI_CHECKS=false DISABLE_STUB_VALIDATION=false ./make-release.sh
export SKIP_ABI_CHECKS="${SKIP_ABI_CHECKS:-true}"
export DISABLE_STUB_VALIDATION="${DISABLE_STUB_VALIDATION:-true}"
# Skip generating unreachable Rust clippy Ninja rules (~430 MB of build graph).
export SOONG_DISABLE_CLIPPY="${SOONG_DISABLE_CLIPPY:-true}"
# Faster linking when only a part of a library changed, up to 10 GB in lineage/out/soong/thinlto-cache
export USE_THINLTO_CACHE="${USE_THINLTO_CACHE:-true}"
# Cache Soong module analysis for faster rebuilds. Uses more RAM: SOONG_INCREMENTAL_ANALYSIS=false ./make-release.sh
export SOONG_INCREMENTAL_ANALYSIS="${SOONG_INCREMENTAL_ANALYSIS:-true}"

# Every app can read these. Without them they are the names of your user and your PC.
export BUILD_USERNAME="android-build"
export BUILD_HOSTNAME="android-build"

# Don't make room for GApps in the system partitions
export WITHOUT_RESERVED_SIZE=true

if declare -F _device_kernel >/dev/null; then
  _info "Building kernel $KERNEL_VERSION for $DEVICE"
  _build_cached_kernel _device_kernel || _die "Kernel build failed!"
  [ "$_kernel_only" = "1" ] && exit 0
fi

cd "$_rom" || exit 1
export NINJA_HIGHMEM_NUM_JOBS="$HIGHMEM_JOBS"
# Android's shell functions rely on unset variables
set +uo pipefail
# shellcheck disable=SC1091
source build/envsetup.sh
# Configure lunch directly instead of calling breakfast: breakfast runs an extra eng dumpvars pass (clobbering
# out/soong/release-config/*) plus roomservice.py, then discards its var cache before _check_used_kernel/build_kernel.
# shellcheck disable=SC1091
source vendor/lineage/vars/aosp_target_release
export LINEAGE_BUILD="$DEVICE"
export TARGET_PRODUCT="lineage_$DEVICE"
export TARGET_RELEASE="$aosp_target_release"
export TARGET_BUILD_VARIANT="$BUILD_VARIANT"
export TARGET_BUILD_TYPE="release"
export TARGET_BUILD_APPS=""

_lunch_cache="$_build/lunch-$DEVICE-$BUILD_VARIANT.cache"
_lunch_key="$DEVICE|$BUILD_VARIANT|$aosp_target_release|$_current_patchset|$(cat "$_sync_stamp" 2>/dev/null)|$(stat -c '%Y:%s' build/make/envsetup.sh vendor/lineage/build/envsetup.sh 2>/dev/null | tr '\n' ',')"
if [ -f "$_lunch_cache" ] && [ -f "out/soong/release-config/release_config-lineage_$DEVICE.vars" ] &&
   [ "$(head -n 1 "$_lunch_cache" 2>/dev/null)" = "# $_lunch_key" ]; then
  # shellcheck disable=SC1090
  source "$_lunch_cache" || _die "Failed to load cached lunch config!"
  BUILD_VAR_CACHE_READY="true"
else
  _awk="prebuilts/build-tools/$(get_host_prebuilt_prefix)/bin/one-true-awk"
  cached_vars=($(cat build/envsetup.sh vendor/lineage/build/envsetup.sh | tr '()' '  ' | "$_awk" '{for(i=1;i<=NF;i++) if($i~/_get_build_var_cached/) print $(i+1)}' | grep -vE "^(print|COMMON_LUNCH_CHOICES)$" | sort -u) TARGET_KERNEL_VERSION TARGET_KERNEL_SOURCE)
  cached_abs_vars=($(cat build/envsetup.sh vendor/lineage/build/envsetup.sh | tr '()' '  ' | "$_awk" '{for(i=1;i<=NF;i++) if($i~/_get_abs_build_var_cached/) print $(i+1)}' | grep -vE "^(print|COMMON_LUNCH_CHOICES)$" | sort -u))
  _lunch_script="$(build/soong/soong_ui.bash --dumpvars-mode \
    --vars="${cached_vars[*]}" \
    --abs-vars="${cached_abs_vars[*]}" \
    --var-prefix=var_cache_ \
    --abs-var-prefix=abs_var_cache_)" || _die "Product configuration failed for $TARGET_PRODUCT!"
  eval "$_lunch_script" || _die "Failed to evaluate product configuration!"
  BUILD_VAR_CACHE_READY="true"
  {
    printf '# %s\ncached_vars=(%s)\ncached_abs_vars=(%s)\n%s\n' \
      "$_lunch_key" "${cached_vars[*]}" "${cached_abs_vars[*]}" "$_lunch_script"
  } > "$_lunch_cache.tmp" && mv "$_lunch_cache.tmp" "$_lunch_cache"
  unset _lunch_script _awk
fi
export TARGET_PRODUCT="$(_get_build_var_cached TARGET_PRODUCT)"
export TARGET_BUILD_VARIANT="$(_get_build_var_cached TARGET_BUILD_VARIANT)"
set_stuff_for_environment
printconfig
_lunch_store_leftovers "$TARGET_PRODUCT" "$TARGET_RELEASE" "$TARGET_BUILD_VARIANT"

# The emulator doesn't tell, _device_kernel already built its kernel
declare -F _device_kernel >/dev/null || _check_used_kernel

if [ "$KERNEL_KIND" = "workspace" ]; then
  _info "Building kernel $KERNEL_SOURCE"
  # Without SKIP_KERNEL_SYNC, build_kernel would check out upstream and drop our patches
  export SKIP_KERNEL_SYNC=1
  _build_cached_kernel build_kernel || _die "Kernel build failed!"
fi
destroy_build_var_cache
[ "$_kernel_only" = "1" ] && exit 0

# Android recognises an update by the build date, which is only renewed when this number changes. Without it,
# a build which only changes code can keep the old date, then a dirty flash uses old caches and certificates.
export BUILD_NUMBER="${BUILD_NUMBER:-$(date +%s)}"

_info "Building $PROJECT_NAME for $DEVICE"
for _target in $ROM_TARGETS; do
  mka "$_target" -j"$BUILD_JOBS" || _die "ROM build failed! ($_target)"
done
set -uo pipefail

_product="$_rom/out/target/product/$PRODUCT_DIR"
# Newest one, older builds stay in the same folder
_zip="$(find "$_product" -maxdepth 1 -name "$ROM_ZIP" -printf '%T@ %p\n' | sort -n | tail -n 1 | cut -d' ' -f2-)"
[ -n "$_zip" ] || _die "The build finished, but there is no $ROM_ZIP in $_product"

_name="$(basename "$_zip" .zip)"
# The emulator zip always has the same name
[[ "$_name" == lineage-* ]] || _name="$PROJECT_NAME-$LINEAGE_BRANCH-$(date +%Y%m%d)-$DEVICE"
_dest="$_out_dir/$_name"
mkdir -p "$_dest"
_copy_if_changed() {
  local _src="$1" _dst="$2/$(basename "$1")"
  if [ ! -f "$_dst" ] || [ "$(stat -c '%s:%.9Y' "$_src")" != "$(stat -c '%s:%.9Y' "$_dst")" ]; then
    cp -p --reflink=auto "$_src" "$_dst" || exit 1
    _artifacts_changed=1
  fi
}
_artifacts_changed=0
_copy_if_changed "$_zip" "$_dest"
for _image in $FLASH_IMAGES; do
  [ -f "$_product/$_image.img" ] && _copy_if_changed "$_product/$_image.img" "$_dest"
done
cp -p "$_source_stamp" "$_dest/" || exit 1
if [ "$_artifacts_changed" = "1" ] || [ ! -s "$_dest/SHA256SUMS" ]; then
  (cd "$_dest" && find . -name '*.zip' -o -name '*.img' | sort | xargs sha256sum > SHA256SUMS)
fi
_info "Done: $_dest"

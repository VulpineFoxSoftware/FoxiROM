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
if [ "$(cat "$_source_stamp" 2>/dev/null)" != "$(printf 'device=%s\npatchset=%s' "$DEVICE" "$(_patchset_id)")" ]; then
  _die "The source doesn't match patches/ and $DEVICE — run ./make-source.sh."
fi

# Android's build system signs with the keys in vendor/lineage-priv/keys
DEVICE="$DEVICE" KEYS_DIR="$KEYS_DIR" bash "$_script_dir/make-keys.sh" --check || exit 1
mkdir -p "$_rom/vendor/lineage-priv" && ln -sfn "$KEYS_DIR" "$_rom/vendor/lineage-priv/keys" || exit 1

# Read by vendor/lineage/config/version.mk
export TARGET_UNOFFICIAL_BUILD_ID="$PROJECT_NAME-$PROJECT_VERSION"
# Not an environment variable: each new value would start the whole build configuration again
_version_prop="$_rom/vendor/foxirom/version/product.prop"
mkdir -p "$(dirname "$_version_prop")" || exit 1
_version="ro.foxirom.version=$PROJECT_VERSION-$(date -u +%Y%m%d)-$(_patchset_id)"
[ "$(cat "$_version_prop" 2>/dev/null)" = "$_version" ] || echo "$_version" > "$_version_prop" || exit 1

# Skip checks which only compare the ABI and API with Google's reference files, they don't change the ROM.
# To check a patch which changes a public API: SKIP_ABI_CHECKS=false DISABLE_STUB_VALIDATION=false ./make-release.sh
export SKIP_ABI_CHECKS="${SKIP_ABI_CHECKS:-true}"
export DISABLE_STUB_VALIDATION="${DISABLE_STUB_VALIDATION:-true}"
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
# breakfast configures an eng build first, then ours. The files are the same afterwards, but look new, and Kati
# would start from zero. So give them their old date back.
_release_config="$_rom/out/soong/release-config"
rm -rf "$_build/release-config"
[ ! -d "$_release_config" ] || cp -a "$_release_config" "$_build/release-config" || exit 1
# Android's shell functions rely on unset variables
set +uo pipefail
# shellcheck disable=SC1091
source build/envsetup.sh
breakfast "$DEVICE" "$BUILD_VARIANT" || _die "breakfast failed!"
# The emulator doesn't tell, _device_kernel already built its kernel
declare -F _device_kernel >/dev/null || _check_used_kernel
for _file in "$_build"/release-config/*.vars; do
  _new="$_release_config/$(basename "$_file")"
  cmp -s "$_file" "$_new" && touch -r "$_file" "$_new"
done

if [ "$KERNEL_KIND" = "workspace" ]; then
  _info "Building kernel $KERNEL_SOURCE"
  # Without SKIP_KERNEL_SYNC, build_kernel would check out upstream and drop our patches
  export SKIP_KERNEL_SYNC=1
  _build_cached_kernel build_kernel || _die "Kernel build failed!"
fi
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
cp "$_zip" "$_dest/" || exit 1
for _image in $FLASH_IMAGES; do
  [ -f "$_product/$_image.img" ] && { cp "$_product/$_image.img" "$_dest/" || exit 1; }
done
cp "$_source_stamp" "$_dest/" || exit 1
(cd "$_dest" && find . -name '*.zip' -o -name '*.img' | sort | xargs sha256sum > SHA256SUMS)
_info "Done: $_dest"

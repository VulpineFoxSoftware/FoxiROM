# Android emulator (AVD), x86_64. Read by _load_device: LineageOS has no kernel build for it.
KERNEL_VERSION="6.12"

# The kernel source is a part of the ROM tree, but compiled by _device_kernel below
KERNEL_KIND="inline"
KERNEL_SOURCE=""
KERNEL_COMMON="kernel/platform/kernel-$KERNEL_VERSION/common"

# The emulator image takes its kernel and modules from here. Our build overwrites them, make-source.sh
# restores Google's.
KERNEL_OUTPUT_REPO="prebuilts/qemu-kernel"

# Without droid: it only adds checks, host tools and files which are not in the image
ROM_TARGETS="emu_img_zip"
ROM_ZIP="sdk-repo-linux-system-images.zip"
PRODUCT_DIR="emu64x"
FLASH_IMAGES=""

# EROFS can't be written at all, not even by root (default: ext4)
export EMULATOR_RO_PARTITION_FS="erofs"

# Called by make-release.sh if the kernel changed. Without kernel patches the image keeps Google's prebuilt kernel.
_device_kernel() {
  local _tree="$_rom/kernel/platform/kernel-$KERNEL_VERSION" _dist="$_build/kernel-dist"
  local _to="$_rom/$KERNEL_OUTPUT_REPO/x86_64/$KERNEL_VERSION"

  if ! _has_kernel_patches; then
    echo "Using the prebuilt kernel (no patches in kernel/$KERNEL_VERSION/common)"
    return 0
  fi

  rm -rf "$_dist"
  (cd "$_tree" && tools/bazel run --config=stamp \
    //common-modules/virtual-device:virtual_device_x86_64_dist -- --destdir="$_dist") || return 1

  # Same layout as update_emu_kernels.sh in prebuilts/qemu-kernel. Always the kernel and all modules
  # together: a module only loads into the kernel it was built with.
  rm -rf "$_to/gki_modules" "$_to/goldfish_modules"
  mkdir -p "$_to/gki_modules" "$_to/goldfish_modules" || return 1
  cp "$_dist"/*.ko "$_to/goldfish_modules/" || return 1
  # The modules of the core kernel (GKI), signed
  tar -xzf "$_dist/system_dlkm_staging_archive.tar.gz" -C "$_to/gki_modules" --strip-components=4 \
    --wildcards './flatten/lib/modules/*.ko' || return 1
  cp "$_dist/bzImage" "$_to/kernel-$KERNEL_VERSION" || return 1
  rm -rf "$_dist"
}

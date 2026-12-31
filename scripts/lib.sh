# Shared functions, sourced after conf.sh

yellow="\033[1;33m"
red="\033[1;31m"
green="\033[1;32m"
reset="\033[0m"

_info() { echo -e "${green}[[[ $* ]]]${reset}"; }
_die() { echo -e "${red}$*${reset}" >&2; exit 1; }

# What the patched repositories remember:
#   refs/foxirom/base = upstream commit under our patches
#   refs/foxirom/head = last commit we made
_base_ref="refs/foxirom/base"
_head_ref="refs/foxirom/head"

# Sets everything which depends on DEVICE. Not in conf.sh, because make-source.sh asks LineageOS first.
_load_device() {
  KERNEL_VERSION="" KERNEL_KIND="" KERNEL_SOURCE="" KERNEL_COMMON="" KERNEL_OUTPUT_REPO=""

  # For a phone
  ROM_TARGETS="bacon"
  ROM_ZIP="lineage-*-$DEVICE.zip"
  PRODUCT_DIR="$DEVICE"
  FLASH_IMAGES="boot init_boot vendor_boot vendor_kernel_boot dtbo vbmeta recovery"

  if [ "$DEVICE" = "$_emulator" ]; then
    _device_file="$_scripts/emulator.sh"
  else
    _device_file="$_known_dir/$DEVICE.sh"
    [ -f "$_device_file" ] || _die "$DEVICE was not downloaded yet — run DEVICE=$DEVICE ./make-source.sh."
    # Sign the images with our own key too. Only some devices read this, like the Pixels. They are still not
    # verified at boot: that needs WITH_AVB=true.
    export AVB_CUSTOM_KEY_PATH="vendor/lineage-priv/keys/avb.pem"
    export AVB_CUSTOM_ALGORITHM="SHA256_RSA4096"
  fi
  # shellcheck disable=SC1090
  source "$_device_file"

  HIGHMEM_JOBS="${HIGHMEM_JOBS:-$(_calc_highmem_jobs)}"

  # workspace: the kernel is its own repo checkout, built by LineageOS' build_kernel
  # inline:    the kernel is a repository of the ROM tree, built together with the ROM
  case "$KERNEL_KIND" in
    workspace)
      _kernel_tree="$_rom/out-kernel/$KERNEL_SOURCE"
      # Unknown until make-source.sh downloaded the manifest of the kernel
      KERNEL_COMMON="$(sed -n '/name="kernel\/common"/s/.* path="\([^"]*\)".*/\1/p' \
        "$_kernel_tree/.repo/manifests/default.xml" 2>/dev/null)"
      ;;
    inline) _kernel_tree="$_rom" ;;
    *) _die "$_device_file: KERNEL_KIND must be workspace or inline" ;;
  esac
}

_calc_highmem_jobs() {
  local _out="$_rom/out" _mem_kb _mem_gb _usable_gb _jobs _max_cpus _is_incremental=0
  _mem_kb="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null)"
  if [ -z "$_mem_kb" ] || [ "$_mem_kb" -le 0 ]; then
    echo 1
    return
  fi
  _mem_gb=$(( _mem_kb / 1024 / 1024 ))

  if [ -s "$_out/.ninja_log" ] ||
     [ -f "$_out/target/product/$PRODUCT_DIR/system/build.prop" ] ||
     compgen -G "$_out/target/product/$PRODUCT_DIR/*.img" >/dev/null 2>&1; then
    _is_incremental=1
  fi

  _usable_gb=$(( _mem_gb - 8 ))
  [ "$_usable_gb" -lt 1 ] && _usable_gb=1

  if [ "$_is_incremental" -eq 1 ]; then
    _jobs=$(( _usable_gb / 6 ))
  else
    _jobs=$(( _usable_gb / 8 ))
  fi

  _max_cpus=$(( $(nproc 2>/dev/null || echo 2) / 2 ))
  [ "$_jobs" -gt "$_max_cpus" ] && _jobs="$_max_cpus"
  [ "$_jobs" -lt 1 ] && _jobs=1
  echo "$_jobs"
}

# Asks LineageOS which repositories and which kernel the device has. Needs repo init first.
_update_device() {
  mkdir -p "$_known_dir" || return 1
  if [ "$DEVICE" = "$_emulator" ]; then
    # Only the kernel source is missing in the main manifest
    # shellcheck disable=SC1091
    printf '<manifest>\n  <include name="manifests/snippets/kernel-%s.xml" />\n</manifest>\n' \
      "$(source "$_scripts/emulator.sh" && echo "$KERNEL_VERSION")" > "$_known_dir/$DEVICE.xml"
    return
  fi
  python3 "$_scripts/lineage-devices.py" resolve "$LINEAGE_BRANCH" "$_rom" "$DEVICE" "$_known_dir/.new" || return 1
  # Before the download, and before the device counts as known
  # shellcheck disable=SC1091
  _check_kernel_patched "$(source "$_known_dir/.new.sh" && echo "$KERNEL_VERSION")"
  mv "$_known_dir/.new.sh" "$_known_dir/$DEVICE.sh" && mv "$_known_dir/.new.xml" "$_known_dir/$DEVICE.xml"
}

# Prints "<patch>|<repository>" for every patch below $1. The folder of a patch, relative to $1,
# is the path of its repository relative to $2.
_scan_patches() {
  local _from="$1" _to="$2" _patch _rel
  [ -d "$_from" ] || return 0
  find "$_from" -type f -name '*.patch' | LC_ALL=C sort | while IFS= read -r _patch; do
    _rel="$(dirname "${_patch#"$_from"/}")"
    if [ "$_rel" = "." ]; then
      echo "$_patch|$_to"
    else
      echo "$_patch|$_to/$_rel"
    fi
  done
}

# All patches for this device, in the order they are applied
_selected_patches() {
  _scan_patches "$_patch_dir/rom" "$_rom"
  _scan_patches "$_patch_dir/device/$DEVICE" "$_rom"
  _scan_patches "$_patch_dir/kernel/$KERNEL_VERSION/common" "$_kernel_tree/$KERNEL_COMMON"
  if [ -n "$KERNEL_SOURCE" ]; then
    _scan_patches "$_patch_dir/kernel/$KERNEL_VERSION/${KERNEL_SOURCE//\//_}" "$_kernel_tree"
  fi
}

# Is there a patch for the core kernel? Without one, a device can use Google's prebuilt kernel.
_has_kernel_patches() {
  [ -n "$(_selected_patches | awk -F'|' -v repo="$_kernel_tree/$KERNEL_COMMON" '$2 == repo')" ]
}

# Writes one manifest for all devices which were ever synced here, so changing the device downloads nothing.
# Repositories which several devices need are only in it once. To get rid of a device, delete its files in
# build/known-devices.
_write_manifest() {
  python3 - "$_rom/.repo" "$_known_dir"/*.xml > "$_manifest.new" <<'EOF' || return 1
import os
import sys
import xml.etree.ElementTree as ET

merged = ET.Element("manifest")
seen = {}
for file in sys.argv[2:]:
    for element in ET.parse(file).getroot():
        element.tail = None
        key = (element.tag, element.get("path") or element.get("name"))
        content = ET.tostring(element)
        if key not in seen:
            seen[key] = (content, file)
            merged.append(element)
        elif seen[key][0] != content:
            sys.exit(f"{file} and {seen[key][1]} want different versions of {key[1]}. "
                     "Delete the files of the device which you don't need.")

# repo refuses a manifest with the same path twice. LineageOS had that in a list of a kernel once. Then use a copy
# of the list with only the first one, until it's fixed there.
for include in merged.findall("include"):
    name = include.get("name")
    file = os.path.join(sys.argv[1], name)
    projects = list(ET.parse(file).getroot()) if os.path.isfile(file) else []
    first = {}
    for project in projects:
        first.setdefault((project.tag, project.get("path") or project.get("name")), project)
    if len(first) != len(projects):
        for project in projects:
            path = project.get("path") or project.get("name")
            if first[project.tag, path] is not project:
                print(f"{name} has {path} twice, not using {project.get('name')}", file=sys.stderr)
        merged.remove(include)
        merged.extend(first.values())
ET.indent(merged)
print(ET.tostring(merged, encoding="unicode"))
EOF
  mv "$_manifest.new" "$_manifest"
}

# What a complete sync was for. $1 = our manifest
_sync_id() {
  echo "$UPSTREAM_URL $LINEAGE_BRANCH depth=$SYNC_DEPTH $(sha256sum < "$1" | cut -c1-16)"
}

# Run by repo forall in each repository. Prints its path if upstream has another commit than we do, or if
# the server didn't answer. Most repositories are pinned to a tag or commit: they only change with the manifest.
_check_upstream='
  case "$REPO_RREV" in refs/tags/*) exit 0 ;; esac
  if printf %s "$REPO_RREV" | grep -qxE "[0-9a-f]{40}"; then exit 0; fi
  _new="$(git ls-remote "$REPO_REMOTE" "refs/heads/${REPO_RREV#refs/heads/}" | cut -f1)"
  [ "$_new" = "$(git rev-parse HEAD)" ] || echo "$REPO_PATH"
'

# Updates the repo checkout in the current folder, after repo init. $1 = its stamp file, $2 = our manifest, the
# rest goes to repo sync.
# Downloads everything if there was no complete sync yet or the manifest changed, else only what changed upstream.
_sync_tree() {
  local _stamp="$1" _id _list _changed=()
  _id="$(_sync_id "$2") $(git -C .repo/manifests rev-parse HEAD)" || return 1
  shift 2
  if [ "$(cat "$_stamp" 2>/dev/null)" = "$_id" ]; then
    echo "Checking for upstream changes"
    _list="$(repo forall -j "$CHECK_JOBS" -c "$_check_upstream")" || return 1
    if [ -z "$_list" ]; then
      echo "Nothing new"
      return 0
    fi
    mapfile -t _changed <<< "$_list"
    printf 'Changed: %s\n' "${_changed[@]}"
  else
    rm -f "$_stamp"
  fi
  repo sync -c --detach -j "$SYNC_JOBS" "$@" "${_changed[@]}" || return 1
  echo "$_id" > "$_stamp"
}

# Downloads $1 with the SHA-256 $2 to $3, if it isn't there yet
_download() {
  [ "$(sha256sum "$3" 2>/dev/null | cut -d' ' -f1)" != "$2" ] || return 0
  _info "Downloading $(basename "$1")"
  mkdir -p "$(dirname "$3")"
  curl -fL --progress-bar -o "$3.part" "$1" || _die "Can't download $1"
  [ "$(sha256sum "$3.part" | cut -d' ' -f1)" = "$2" ] || _die "$1 has another content than expected (SHA-256)!"
  mv "$3.part" "$3"
}

# Puts microg/ and the original apps from release.txt into the ROM. They keep their date, so nothing is built again.
_add_microg() {
  local _package _hash _url _to="$_rom/vendor/foxirom/microg"
  rm -rf "$_to"
  [ "$BUNDLE_MICROG" = "1" ] || return 0
  mkdir -p "$(dirname "$_to")" && cp -Rp "$_microg" "$_to" || return 1
  while read -r _package _hash _url; do
    [ "$_package" != "#" ] || continue
    _download "$_url" "$_hash" "$_build/microg/$_package.apk"
    cp -p --reflink=auto "$_build/microg/$_package.apk" "$_to/" || return 1
  done < "$_microg/release.txt"
}

# Puts foxirom/ into the ROM with its dates, and adds the libraries from appsource/libraries.txt
_add_apps() {
  local _file _hash _url _from _to="$_rom/vendor/foxirom/apps"
  # The last two are where they were before
  rm -rf "$_to" "$_rom/vendor/foxirom/appsource" "$_rom/vendor/foxirom/search"
  mkdir -p "$(dirname "$_to")" && cp -Rp "$_apps" "$_to" || return 1
  _to="$_to/appsource"
  if [ "$DOWNLOAD_APPS" != "1" ]; then
    rm -rf "$_to"
    return 0
  fi
  while read -r _file _hash _url; do
    [ "$_file" != "#" ] || continue
    _from="$_build/appsource/$_file"
    _download "$_url" "$_hash" "$_from"
    if [[ "$_file" == *.aar ]]; then
      # Only the code, the rest isn't needed
      unzip -p "$_from" classes.jar > "$_to/${_file%.aar}.jar" && touch -r "$_from" "$_to/${_file%.aar}.jar" || return 1
    else
      cp -p --reflink=auto "$_from" "$_to/" || return 1
    fi
  done < "$_to/libraries.txt"
}

# Short id of the selected patches (names and contents), the translations, microG, our apps and the device
_patchset_id() {
  local _patch _repo
  {
    echo "$DEVICE $LINEAGE_BRANCH"
    _selected_patches | while IFS='|' read -r _patch _repo; do
      echo "${_patch#"$_patch_dir"/}"
      cat "$_patch"
    done
    cat "$_translations"/{own,generated}/*.xml 2>/dev/null
    echo "microG $BUNDLE_MICROG"
    echo "appsource $DOWNLOAD_APPS"
    find "$_microg" "$_apps" -type f -print0 | LC_ALL=C sort -z | xargs -0 cat
  } | sha256sum | cut -c1-8
}

# Patches in a folder which isn't used, so a typo in a folder name doesn't go unnoticed
_print_unused_patches() {
  local _patch
  LC_ALL=C comm -13 <(_selected_patches | cut -d'|' -f1 | LC_ALL=C sort) \
           <(find "$_patch_dir" -type f -name '*.patch' | LC_ALL=C sort) |
    while IFS= read -r _patch; do
      echo -e "${yellow}Not used for $DEVICE (kernel $KERNEL_VERSION):${reset} ${_patch#"$_patch_dir"/}"
    done
}

# Puts the source of the ROM back to what upstream has
_reset_repos() {
  local _repo _file
  # Built kernels, of all devices. make-release.sh puts them back.
  while IFS= read -r _repo; do
    [ -e "$_rom/$_repo/.git" ] || continue
    git -C "$_rom/$_repo" checkout -q HEAD -- . || exit 1
    git -C "$_rom/$_repo" clean -fdq || exit 1
  done < <(for _file in "$_scripts/emulator.sh" "$_known_dir"/*.sh; do
    # shellcheck disable=SC1090
    [ -f "$_file" ] && (KERNEL_OUTPUT_REPO=""; source "$_file"; echo "$KERNEL_OUTPUT_REPO")
  done | grep . | sort -u)
  _reset_patched_repos
}

# Puts every repository in $_patched_list back on its upstream commit. Checks all of them first, so it either
# resets everything or changes nothing.
_reset_patched_repos() {
  local _repo _head _ours _problems=""
  [ -f "$_patched_list" ] || return 0
  while IFS= read -r _repo; do
    # Absolute in lists written by older versions
    [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
    [ -e "$_repo/.git" ] || continue
    _ours="$(git -C "$_repo" rev-parse -q --verify "$_head_ref")" || continue
    _head="$(git -C "$_repo" rev-parse HEAD)" || exit 1
    if [ -n "$(git -C "$_repo" status --porcelain --untracked-files=no)" ]; then
      _problems+="  $_repo (uncommitted edits)\n"
    elif [ "$_head" != "$_ours" ] && git -C "$_repo" merge-base --is-ancestor "$_ours" "$_head"; then
      _problems+="  $_repo (own commits)\n"
    fi
  done < "$_patched_list"

  if [ -n "$_problems" ] && [ "$DISCARD_CHANGES" != "1" ]; then
    _die "These repositories have changes which aren't in patches/:\n${_problems}Save them with ${_save_command:-./make-patch.sh}, or set DISCARD_CHANGES=1 to lose them."
  fi

  _save_times
  while IFS= read -r _repo; do
    # Absolute in lists written by older versions
    [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
    [ -e "$_repo/.git" ] || continue
    _ours="$(git -C "$_repo" rev-parse -q --verify "$_head_ref")" || continue
    # Not on top of our patches = a manual repo sync moved it, so HEAD is already upstream
    if git -C "$_repo" merge-base --is-ancestor "$_ours" HEAD; then
      git -C "$_repo" reset -q --hard "$_base_ref" || exit 1
    elif [ "$DISCARD_CHANGES" = "1" ]; then
      git -C "$_repo" reset -q --hard || exit 1
    fi
    git -C "$_repo" update-ref -d "$_base_ref" || exit 1
    git -C "$_repo" update-ref -d "$_head_ref" || exit 1
  done < "$_patched_list"
  : > "$_patched_list"
}

# Taking the patches out and applying them again gives every patched file a new date, and Android would build
# everything which depends on it again. So remember date and content of these files before...
_save_times() {
  local _repo _blob _file
  # The last run stopped before it gave the dates back, so the saved ones are still the right ones
  [ ! -f "$_times_list-unused" ] || return 0
  [ -s "$_patched_list" ] || return 0
  while IFS= read -r _repo; do
    [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
    # Only if exactly our commits are checked out
    [ -e "$_repo/.git" ] && git -C "$_repo" diff --quiet "$_head_ref" -- 2>/dev/null || continue
    git -C "$_repo" diff --raw --no-renames --no-abbrev --diff-filter=d "$_base_ref" "$_head_ref" |
      while IFS=$'\t' read -r _blob _file; do
        read -r _ _ _ _blob _ <<< "$_blob"
        echo "$(stat -c %.9Y "$_repo/$_file")|$_blob|$_repo|$_file"
      done
  done < "$_patched_list" > "$_times_list.new"
  touch "$_times_list-unused" && mv "$_times_list.new" "$_times_list"
}

# ... and give the old date back to those with the same content.
_restore_times() {
  local _time _blob _repo _file
  [ -f "$_times_list" ] || return 0
  while IFS='|' read -r _time _blob _repo _file; do
    [ "$(git -C "$_repo" rev-parse -q --verify "HEAD:$_file" 2>/dev/null)" = "$_blob" ] &&
      touch -c -d "@$_time" "$_repo/$_file"
  done < "$_times_list"
  rm -f "$_times_list-unused"
}

# Commits what is staged in $1 with the message $2. Name and date are fixed, so the same patches on
# the same upstream commit always give the same commit id.
_commit_staged() {
  local _repo="$1" _date
  if ! git -C "$_repo" rev-parse -q --verify "$_base_ref" >/dev/null; then
    # Relative, so the project folder can be moved
    echo "${_repo#"$_root"/}" >> "$_patched_list"
    git -C "$_repo" update-ref "$_base_ref" HEAD || return 1
    git -C "$_repo" update-ref "$_head_ref" HEAD || return 1
  fi
  _date="$(git -C "$_repo" log -1 --format=%cI "$_base_ref")" || return 1
  GIT_AUTHOR_NAME="$PROJECT_NAME" GIT_AUTHOR_EMAIL="patches@localhost" GIT_AUTHOR_DATE="$_date" \
  GIT_COMMITTER_NAME="$PROJECT_NAME" GIT_COMMITTER_EMAIL="patches@localhost" GIT_COMMITTER_DATE="$_date" \
    git -C "$_repo" -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q --no-verify -m "[$PROJECT_NAME] $2" || return 1
  git -C "$_repo" update-ref "$_head_ref" HEAD
}

# Applies patch $1 to repository $2 as one commit. git apply is atomic: a failure changes nothing.
_apply_patch() {
  # After copying the tree, git thinks every file changed until its cached file info is refreshed
  git -C "$2" update-index -q --refresh >/dev/null 2>&1
  git -C "$2" apply --index --whitespace=nowarn "$1" >>"$_patch_log" 2>&1 &&
    _commit_staged "$2" "$(basename "$1")" >>"$_patch_log" 2>&1
}

# Without its own .git, git would silently use a repository further up
_check_repo() {
  [ -e "$2/.git" ] || _die "${1#"$_patch_dir"/}: ${2#"$_root"/} is not a repository. The folder of a patch must be the path of a repository."
}

# Prints the version in the Makefile $1, like 6.12
_makefile_version() {
  awk '$1 == "VERSION" {v = $3} $1 == "PATCHLEVEL" {p = $3} END {print v "." p}' "$1"
}

_check_kernel_version() {
  local _makefile="$_kernel_tree/$KERNEL_COMMON/Makefile" _version
  [ -f "$_makefile" ] || _die "Missing $_makefile (wrong KERNEL_COMMON in $_device_file?)"
  _version="$(_makefile_version "$_makefile")"
  [ "$_version" = "$KERNEL_VERSION" ] ||
    _die "The kernel is $_version, but $_device_file says $KERNEL_VERSION. Its patches would be for the wrong kernel."
}

# $1 = kernel version. Without this, a device could silently miss the protection which the patches add.
_check_kernel_patched() {
  [ -z "$(_scan_patches "$_patch_dir/kernel/$1/common" "")" ] || return 0
  [ "$ALLOW_UNPATCHED_KERNEL" = "1" ] ||
    _die "$DEVICE has kernel $1, but there are no patches in patches/kernel/$1/common.\nPort them first, or set ALLOW_UNPATCHED_KERNEL=1 for a test without them."
  echo -e "${yellow}Kernel $1 is not patched (ALLOW_UNPATCHED_KERNEL=1)${reset}"
}

# Compares the kernel which Android's build system uses with the one we patched. Needs breakfast first.
_check_used_kernel() {
  local _used _ours
  if [ "$KERNEL_KIND" = "workspace" ]; then
    _used="$(get_build_var TARGET_KERNEL_PLATFORM_SOURCE)"
    _ours="$KERNEL_SOURCE"
  elif [[ "$KERNEL_COMMON" == kernel/platform/* ]]; then
    _used="$(get_build_var TARGET_KERNEL_VERSION)"
    _ours="$KERNEL_VERSION"
  else
    _used="$(get_build_var TARGET_KERNEL_SOURCE)"
    _ours="$KERNEL_COMMON"
  fi
  [ "${_used%/}" = "$_ours" ] || _die "$DEVICE is built with the kernel '$_used', but we patched '$_ours'."
}

# Changes with everything the kernel of this device is built from: commits, uncommitted edits and settings
_kernel_id() {
  local _path _top _list
  if [ "$KERNEL_KIND" = "workspace" ]; then
    _top="$_kernel_tree"
    _list="$(cat "$_top/.repo/project.list")" || return 1
  else
    _top="$_rom"
    _list="$(grep "^$(dirname "$KERNEL_COMMON")/" "$_top/.repo/project.list")" || return 1
  fi
  {
    cat "$_device_file" "$_kernel_tree/user.bazelrc" 2>/dev/null
    while IFS= read -r _path; do
      echo "$_path $(git -C "$_top/$_path" rev-parse HEAD)"
      git -C "$_top/$_path" status --porcelain
      git -C "$_top/$_path" diff HEAD
    done <<< "$_list"
  } | sha256sum
}

# Builds the kernel with the command $1, which puts it into KERNEL_OUTPUT_REPO. If nothing changed since the last
# build, the saved files are put back instead. They keep their old date, so Android doesn't build more because of it.
_build_cached_kernel() {
  local _repo="$_rom/$KERNEL_OUTPUT_REPO" _saved="$_build/kernels/$DEVICE" _id _file
  _id="$(_kernel_id)" || return 1
  if [ "$(cat "$_saved/id" 2>/dev/null)" = "$_id" ]; then
    echo "The kernel didn't change since its last build"
    while IFS= read -r -d '' _file; do
      rm -f "${_repo:?}/$_file"
    done < "$_saved/deleted"
    tar -xf "$_saved/files.tar" -C "$_repo"
    return
  fi
  rm -rf "$_saved"
  "$1" || return 1
  mkdir -p "$_saved" || return 1
  git -C "$_repo" ls-files -z --deleted > "$_saved/deleted" || return 1
  git -C "$_repo" ls-files -z --modified --others --deduplicate | while IFS= read -r -d '' _file; do
    [ ! -e "$_repo/$_file" ] || printf '%s\0' "$_file"
  done > "$_saved/files" || return 1
  # posix keeps the dates exact, not only to the second
  tar --format=posix -cf "$_saved/files.tar" -C "$_repo" --null --no-recursion -T "$_saved/files" || return 1
  echo "$_id" > "$_saved/id"
}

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
  _cur="$(git rev-parse -q --verify refs/foxirom/base || git rev-parse HEAD)"
  _new="$(git ls-remote "$REPO_REMOTE" "refs/heads/${REPO_RREV#refs/heads/}" | cut -f1)"
  [ "$_new" = "$_cur" ] || echo "$REPO_PATH"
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
  _prepare_tree_for_sync "$(pwd)" "${_changed[@]}" || return 1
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

# Syncs directory $1 into $2 in-place without recreating unchanged directories (preserving inodes for Soong's Finder).
# Remaining arguments are relative paths inside $2 managed by the caller and left alone during cleanup.
_sync_dir_inplace() {
  python3 - "$@" <<'EOF'
import os
import shutil
import sys

src, dst, keep = sys.argv[1], sys.argv[2], set(sys.argv[3:])
expected_files, expected_dirs = set(keep), {"."}
for rel in keep:
    d = os.path.dirname(rel)
    while d:
        expected_dirs.add(d)
        d = os.path.dirname(d)

os.makedirs(dst, exist_ok=True)
for root, dirs, files in os.walk(src):
    rel_root = os.path.relpath(root, src)
    expected_dirs.add(rel_root)
    dst_root = dst if rel_root == "." else os.path.join(dst, rel_root)
    os.makedirs(dst_root, exist_ok=True)
    for name in files:
        rel_file = name if rel_root == "." else f"{rel_root}/{name}"
        if rel_file in keep:
            continue
        expected_files.add(rel_file)
        sfile = os.path.join(root, name)
        dfile = os.path.join(dst_root, name)
        sst = os.lstat(sfile)
        try:
            dst_st = os.lstat(dfile)
            if dst_st.st_size == sst.st_size and dst_st.st_mtime_ns == sst.st_mtime_ns:
                continue
            os.unlink(dfile)
        except FileNotFoundError:
            pass
        shutil.copy2(sfile, dfile, follow_symlinks=False)

for root, dirs, files in os.walk(dst, topdown=False):
    rel_root = os.path.relpath(root, dst)
    for name in files:
        rel_file = name if rel_root == "." else f"{rel_root}/{name}"
        if rel_file not in expected_files:
            os.unlink(os.path.join(root, name))
    for name in dirs:
        rel_dir = name if rel_root == "." else f"{rel_root}/{name}"
        if rel_dir not in expected_dirs:
            shutil.rmtree(os.path.join(root, name))
EOF
}

# Puts microg/ and the original apps from release.txt into the ROM. They keep their date, so nothing is built again.
_add_microg() {
  local _package _hash _url _from _dst _keep=() _to="$_rom/vendor/foxirom/microg"
  if [ "$BUNDLE_MICROG" != "1" ]; then
    rm -rf "$_to"
    return 0
  fi
  while read -r _package _hash _url; do
    [ "$_package" != "#" ] || continue
    _keep+=("$_package.apk")
  done < "$_microg/release.txt"
  _sync_dir_inplace "$_microg" "$_to" "${_keep[@]}" || return 1
  while read -r _package _hash _url; do
    [ "$_package" != "#" ] || continue
    _from="$_build/microg/$_package.apk"
    _dst="$_to/$_package.apk"
    _download "$_url" "$_hash" "$_from"
    if [ ! -f "$_dst" ] || [ "$(stat -c '%s:%Y' "$_from")" != "$(stat -c '%s:%Y' "$_dst")" ]; then
      cp -p --reflink=auto "$_from" "$_dst" || return 1
    fi
  done < "$_microg/release.txt"
}

# Puts foxirom/ into the ROM with its dates, and adds the libraries from appsource/libraries.txt
_add_apps() {
  local _file _hash _url _from _dst _keep=() _to="$_rom/vendor/foxirom/apps"
  # The last two are where they were before
  rm -rf "$_rom/vendor/foxirom/appsource" "$_rom/vendor/foxirom/search"
  if [ "$DOWNLOAD_APPS" = "1" ]; then
    while read -r _file _hash _url; do
      [ "$_file" != "#" ] || continue
      if [[ "$_file" == *.aar ]]; then
        _keep+=("appsource/${_file%.aar}.jar")
      else
        _keep+=("appsource/$_file")
      fi
    done < "$_apps/appsource/libraries.txt"
  fi
  _sync_dir_inplace "$_apps" "$_to" "${_keep[@]}" || return 1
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
      _dst="$_to/${_file%.aar}.jar"
      if [ ! -f "$_dst" ] || [ "$(stat -c '%.9Y' "$_from")" != "$(stat -c '%.9Y' "$_dst")" ]; then
        # Only the code, the rest isn't needed
        unzip -p "$_from" classes.jar > "$_dst" && touch -r "$_from" "$_dst" || return 1
      fi
    else
      _dst="$_to/$_file"
      if [ ! -f "$_dst" ] || [ "$(stat -c '%s:%.9Y' "$_from")" != "$(stat -c '%s:%.9Y' "$_dst")" ]; then
        cp -p --reflink=auto "$_from" "$_dst" || return 1
      fi
    fi
  done < "$_to/libraries.txt"
}

# Short id of the selected patches (names and contents), the translations, microG, our apps and the device
_patchset_id() {
  {
    echo "$DEVICE $LINEAGE_BRANCH"
    python3 - <(_selected_patches) "$_patch_dir" <<'EOF'
import sys

patches_file, prefix = sys.argv[1], sys.argv[2] + "/"
out = sys.stdout.buffer
with open(patches_file, encoding="utf-8") as pf:
    for line in pf:
        patch = line.rstrip("\n").split("|", 1)[0]
        if not patch:
            continue
        rel = patch[len(prefix):] if patch.startswith(prefix) else patch
        out.write(f"{rel}\n".encode())
        with open(patch, "rb") as f:
            while chunk := f.read(262144):
                out.write(chunk)
EOF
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

# Lists all KERNEL_OUTPUT_REPO paths across known devices
_all_kernel_output_repos() {
  local _file
  for _file in "$_scripts/emulator.sh" "$_known_dir"/*.sh; do
    # shellcheck disable=SC1090
    [ -f "$_file" ] && (KERNEL_OUTPUT_REPO=""; source "$_file"; echo "$KERNEL_OUTPUT_REPO")
  done | grep . | sort -u
}

# Resets built kernel output in $1 (relative to $_rom) back to clean upstream git state
_clean_kernel_output_repo() {
  local _repo="$1"
  [ -n "$_repo" ] && [ -e "$_rom/$_repo/.git" ] || return 0
  git -C "$_rom/$_repo" checkout -q HEAD -- . || exit 1
  git -C "$_rom/$_repo" clean -fdq || exit 1
}

# Puts the source of the ROM back to what upstream has
_reset_repos() {
  local _repo
  # Built kernels, of all devices. make-release.sh puts them back.
  while IFS= read -r _repo; do
    _clean_kernel_output_repo "$_repo"
  done < <(_all_kernel_output_repos)
  _reset_patched_repos
}

# Verifies that no repository in $_patched_list has uncommitted edits or own commits (unless DISCARD_CHANGES=1)
_check_patched_repos() {
  local _problems=""
  [ -s "$_patched_list" ] || return 0
  _problems="$(python3 - "$_root" "$_patched_list" "$_head_ref" <<'EOF'
import concurrent.futures
import os
import subprocess
import sys

root, patched_list, head_ref = sys.argv[1:4]
with open(patched_list, encoding="utf-8") as f:
    raw_repos = [line.strip() for line in f if line.strip()]

def check_one(raw):
    repo = raw if raw.startswith("/") else os.path.join(root, raw)
    if not os.path.exists(os.path.join(repo, ".git")):
        return ""
    r = subprocess.run(["git", "-C", repo, "rev-parse", "-q", "--verify", head_ref],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return ""
    ours = r.stdout.strip()
    r_head = subprocess.run(["git", "-C", repo, "rev-parse", "HEAD"],
                            capture_output=True, text=True)
    if r_head.returncode != 0:
        sys.exit(1)
    head = r_head.stdout.strip()
    r_st = subprocess.run(["git", "-C", repo, "--no-optional-locks", "status",
                           "--porcelain", "--untracked-files=no"],
                          capture_output=True, text=True)
    if r_st.stdout.strip():
        return f"  {repo} (uncommitted edits)\n"
    if head != ours:
        r_anc = subprocess.run(["git", "-C", repo, "merge-base", "--is-ancestor", ours, head])
        if r_anc.returncode == 0:
            return f"  {repo} (own commits)\n"
    return ""

with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
    results = list(pool.map(check_one, raw_repos))
sys.stdout.write("".join(results))
EOF
)" || exit 1

  if [ -n "$_problems" ] && [ "$DISCARD_CHANGES" != "1" ]; then
    _die "These repositories have changes which aren't in patches/:\n${_problems}Save them with ${_save_command:-./make-patch.sh}, or set DISCARD_CHANGES=1 to lose them."
  fi
}

# Resets one patched repository $1 (absolute path) back to $_base_ref and clears its FoxiROM refs/config
_reset_one_patched_repo() {
  local _repo="$1" _ours
  [ -e "$_repo/.git" ] || return 0
  _ours="$(git -C "$_repo" rev-parse -q --verify "$_head_ref")" || return 0
  # Not on top of our patches = a manual repo sync moved it, so HEAD is already upstream
  if git -C "$_repo" merge-base --is-ancestor "$_ours" HEAD; then
    git -C "$_repo" reset -q --hard "$_base_ref" || exit 1
  elif [ "$DISCARD_CHANGES" = "1" ]; then
    git -C "$_repo" reset -q --hard || exit 1
  fi
  git -C "$_repo" update-ref -d "$_base_ref" || exit 1
  git -C "$_repo" update-ref -d "$_head_ref" || exit 1
  git -C "$_repo" config --unset-all foxirom.patchset 2>/dev/null || true
}

# Puts every repository in $_patched_list back on its upstream commit. Checks all of them first, so it either
# resets everything or changes nothing.
_reset_patched_repos() {
  local _repo
  [ -f "$_patched_list" ] || return 0
  _check_patched_repos
  _save_times < "$_patched_list"
  while IFS= read -r _repo; do
    # Absolute in lists written by older versions
    [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
    _reset_one_patched_repo "$_repo"
  done < "$_patched_list"
  : > "$_patched_list"
}

# Resets only the repositories under tree $1 which repo sync is about to update ($2... = relative paths, or empty = all)
_prepare_tree_for_sync() {
  local _tree="${1%/}" _rel _repo _target _match _to_reset=() _kept=()
  shift
  if [ "$_tree" = "${_rom%/}" ]; then
    while IFS= read -r _rel; do
      if [ $# -eq 0 ]; then
        _clean_kernel_output_repo "$_rel"
      else
        for _target in "$@"; do
          [ "$_target" = "$_rel" ] && _clean_kernel_output_repo "$_rel"
        done
      fi
    done < <(_all_kernel_output_repos)
  fi
  [ -s "$_patched_list" ] || return 0
  while IFS= read -r _repo; do
    local _abs="$_repo"
    [[ "$_abs" == /* ]] || _abs="$_root/$_abs"
    _match=0
    if [[ "$_abs" == "$_tree/"* ]]; then
      if [ $# -eq 0 ]; then
        _match=1
      else
        _rel="${_abs#"$_tree"/}"
        for _target in "$@"; do
          [ "$_target" = "$_rel" ] && _match=1 && break
        done
      fi
    fi
    if [ "$_match" = "1" ]; then
      _to_reset+=("$_abs")
    else
      _kept+=("${_abs#"$_root"/}")
    fi
  done < "$_patched_list"
  [ ${#_to_reset[@]} -gt 0 ] || return 0
  printf '%s\n' "${_to_reset[@]}" | _save_times
  for _repo in "${_to_reset[@]}"; do
    _reset_one_patched_repo "$_repo"
  done
  if [ ${#_kept[@]} -gt 0 ]; then
    printf '%s\n' "${_kept[@]}" > "$_patched_list"
  else
    : > "$_patched_list"
  fi
}

# Taking the patches out and applying them again gives every patched file a new date, and Android would build
# everything which depends on it again. So remember date and content of these files before...
# Reads repository paths (absolute or relative to $_root) from stdin.
_save_times() {
  local _repo _blob _file _has_input=0
  # The last run stopped before it gave the dates back, so the saved ones are still the right ones
  [ ! -f "$_times_list-unused" ] || { cat >/dev/null; return 0; }
  while IFS= read -r _repo; do
    [ -n "$_repo" ] || continue
    _has_input=1
    [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
    # Only if exactly our commits are checked out
    [ -e "$_repo/.git" ] && git -C "$_repo" diff --quiet "$_head_ref" -- 2>/dev/null || continue
    git -C "$_repo" diff --raw --no-renames --no-abbrev --diff-filter=d "$_base_ref" "$_head_ref" |
      while IFS=$'\t' read -r _blob _file; do
        read -r _ _ _ _blob _ <<< "$_blob"
        echo "$(stat -c %.9Y "$_repo/$_file")|$_blob|$_repo|$_file"
      done
  done > "$_times_list.new"
  if [ "$_has_input" = "1" ]; then
    touch "$_times_list-unused" && mv "$_times_list.new" "$_times_list"
  else
    rm -f "$_times_list.new"
  fi
}

# ... and give the old date back to those with the same content.
_restore_times() {
  local _time _blob _repo _file
  [ -f "$_times_list" ] || return 0
  while IFS='|' read -r _time _blob _repo _file; do
    [ "$(git -C "$_repo" rev-parse -q --verify "HEAD:$_file" 2>/dev/null)" = "$_blob" ] &&
      touch -c -d "@$_time" "$_repo/$_file"
  done < "$_times_list"
  rm -f "$_times_list-unused" "$_times_list"
}

# Applies selected patches incrementally: repositories already at the exact desired patchset commit stay untouched,
# while changed or removed repositories are reset, re-patched, and have unchanged file timestamps restored.
# Sets _count to total selected patches.
_sync_patches() {
  local _patch _repo _name _hash _plan _to_reset=() _kept=()
  local -A _want_hash=() _skip_repo=() _refreshed_repo=()
  _count=0

  _plan="$(python3 - <(_selected_patches) "$_patch_dir" <<'EOF'
import hashlib
import sys

patches_file, patch_dir = sys.argv[1], sys.argv[2] + "/"
by_repo = {}
order = []
with open(patches_file, encoding="utf-8") as pf:
    for line in pf:
        line = line.rstrip("\n")
        if not line:
            continue
        patch, repo = line.split("|", 1)
        if repo not in by_repo:
            by_repo[repo] = hashlib.sha256()
            order.append(repo)
        rel = patch[len(patch_dir):] if patch.startswith(patch_dir) else patch
        h = by_repo[repo]
        h.update(f"{rel}\0".encode())
        with open(patch, "rb") as f:
            while chunk := f.read(262144):
                h.update(chunk)
for repo in order:
    print(f"{repo}|{by_repo[repo].hexdigest()}")
EOF
)" || return 1

  while IFS='|' read -r _repo _hash; do
    [ -n "$_repo" ] || continue
    _want_hash["$_repo"]="$_hash"
  done <<< "$_plan"

  if [ -s "$_patched_list" ]; then
    while IFS= read -r _repo; do
      [ -n "$_repo" ] || continue
      [[ "$_repo" == /* ]] || _repo="$_root/$_repo"
      local _expected="${_want_hash["$_repo"]:-}" _ours="" _head="" _recorded=""
      if [ -n "$_expected" ] && [ -e "$_repo/.git" ]; then
        _ours="$(git -C "$_repo" rev-parse -q --verify "$_head_ref" 2>/dev/null || true)"
        _head="$(git -C "$_repo" rev-parse -q --verify HEAD 2>/dev/null || true)"
        _recorded="$(git -C "$_repo" config --get foxirom.patchset 2>/dev/null || true)"
      fi
      if [ -n "$_expected" ] && [ -n "$_ours" ] && [ "$_head" = "$_ours" ] &&
         [ "$_recorded" = "$_expected" ] &&
         git -C "$_repo" rev-parse -q --verify "$_base_ref" >/dev/null 2>&1 &&
         [ -z "$(git -C "$_repo" --no-optional-locks status --porcelain --untracked-files=no)" ]; then
        _skip_repo["$_repo"]=1
        _kept+=("${_repo#"$_root"/}")
      else
        _to_reset+=("$_repo")
      fi
    done < "$_patched_list"
  fi

  if [ ${#_to_reset[@]} -gt 0 ]; then
    printf '%s\n' "${_to_reset[@]}" | _save_times
    for _repo in "${_to_reset[@]}"; do
      _reset_one_patched_repo "$_repo"
    done
  fi
  if [ ${#_kept[@]} -gt 0 ]; then
    printf '%s\n' "${_kept[@]}" > "$_patched_list"
  elif [ -f "$_patched_list" ]; then
    : > "$_patched_list"
  fi

  local -A _patched_now=()
  while IFS='|' read -r _patch _repo; do
    [ -n "$_patch" ] || continue
    _name="${_patch#"$_patch_dir"/}"
    _check_repo "$_patch" "$_repo"
    if [ "${_skip_repo["$_repo"]:-0}" = "1" ]; then
      _count=$((_count + 1))
      continue
    fi
    echo -e "Applying ${yellow}${_name}${reset}"
    if [ "${_refreshed_repo["$_repo"]:-0}" != "1" ]; then
      git -C "$_repo" update-index -q --refresh >/dev/null 2>&1
      _refreshed_repo["$_repo"]=1
    fi
    if ! (git -C "$_repo" apply --index --whitespace=nowarn "$_patch" >>"$_patch_log" 2>&1 &&
          _commit_staged "$_repo" "$(basename "$_patch")" >>"$_patch_log" 2>&1); then
      _die "Failed to apply ${_name}! (details: $_patch_log)"
    fi
    _patched_now["$_repo"]=1
    _count=$((_count + 1))
  done < <(_selected_patches)

  for _repo in "${!_patched_now[@]}"; do
    git -C "$_repo" config foxirom.patchset "${_want_hash["$_repo"]}" || return 1
  done

  if [ ${#_to_reset[@]} -gt 0 ] || [ -f "$_times_list-unused" ]; then
    _restore_times
  fi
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
  git -C "$_repo" config --unset-all foxirom.patchset 2>/dev/null || true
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
    _used="$(_get_build_var_cached TARGET_KERNEL_PLATFORM_SOURCE)"
    _ours="$KERNEL_SOURCE"
  elif [[ "$KERNEL_COMMON" == kernel/platform/* ]]; then
    _used="$(_get_build_var_cached TARGET_KERNEL_VERSION)"
    _ours="$KERNEL_VERSION"
  else
    _used="$(_get_build_var_cached TARGET_KERNEL_SOURCE)"
    _ours="$KERNEL_COMMON"
  fi
  [ "${_used%/}" = "$_ours" ] || _die "$DEVICE is built with the kernel '$_used', but we patched '$_ours'."
}

# Changes with everything the kernel of this device is built from: commits, uncommitted edits and settings
_kernel_id() {
  local _top _list
  if [ "$KERNEL_KIND" = "workspace" ]; then
    _top="$_kernel_tree"
    _list="$(cat "$_top/.repo/project.list")" || return 1
  else
    _top="$_rom"
    _list="$(grep "^$(dirname "$KERNEL_COMMON")/" "$_top/.repo/project.list")" || return 1
  fi
  python3 - <(printf '%s\n' "$_list") "$_top" "$_device_file" "$_kernel_tree/user.bazelrc" <<'EOF'
import concurrent.futures
import hashlib
import os
import subprocess
import sys

list_file, top, device_file, bazelrc = sys.argv[1:5]
with open(list_file, encoding="utf-8") as lf:
    paths = [line.rstrip("\n") for line in lf if line.strip()]
h = hashlib.sha256()
for cfg in (device_file, bazelrc):
    if os.path.isfile(cfg):
        with open(cfg, "rb") as f:
            h.update(f.read())

def inspect_repo(rel):
    repo = os.path.join(top, rel)
    r_head = subprocess.run(["git", "-C", repo, "--no-optional-locks", "rev-parse", "HEAD"],
                            capture_output=True)
    head = r_head.stdout.strip()
    out = bytearray(rel.encode() + b" " + head + b"\n")
    r_st = subprocess.run(["git", "-C", repo, "--no-optional-locks", "status", "--porcelain"],
                          capture_output=True)
    if r_st.stdout:
        out.extend(r_st.stdout)
        r_diff = subprocess.run(["git", "-C", repo, "--no-optional-locks", "diff", "HEAD"],
                                capture_output=True)
        out.extend(r_diff.stdout)
    return bytes(out)

with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
    for chunk in pool.map(inspect_repo, paths):
        h.update(chunk)
print(f"{h.hexdigest()}  -")
EOF
}

# Footprint of KERNEL_OUTPUT_REPO for the cached kernel in $1, so already-restored trees skip tar extraction
_kernel_repo_state() {
  local _repo="$1" _saved="$2"
  python3 - "$_repo" "$_saved/deleted" "$_saved/files" <<'EOF'
import hashlib
import os
import sys

repo, deleted_path, files_path = sys.argv[1:4]
for p in (deleted_path, files_path):
    if not os.path.isfile(p):
        sys.exit(1)
h = hashlib.sha256()
with open(deleted_path, "rb") as f:
    for rel in f.read().split(b"\0"):
        if rel and os.path.lexists(os.path.join(repo.encode(), rel)):
            sys.exit(1)
with open(files_path, "rb") as f:
    for rel in f.read().split(b"\0"):
        if not rel:
            continue
        try:
            st = os.lstat(os.path.join(repo.encode(), rel))
        except OSError:
            sys.exit(1)
        h.update(rel + f":{st.st_size}:{st.st_mtime_ns}\n".encode())
print(h.hexdigest())
EOF
}

# Builds the kernel with the command $1, which puts it into KERNEL_OUTPUT_REPO. If nothing changed since the last
# build, the saved files are put back instead. They keep their old date, so Android doesn't build more because of it.
_build_cached_kernel() {
  local _repo="$_rom/$KERNEL_OUTPUT_REPO" _saved="$_build/kernels/$DEVICE" _id _file _state
  _id="$(_kernel_id)" || return 1
  if [ "$(cat "$_saved/id" 2>/dev/null)" = "$_id" ]; then
    echo "The kernel didn't change since its last build"
    if [ -f "$_saved/applied" ] && _state="$(_kernel_repo_state "$_repo" "$_saved" 2>/dev/null)" &&
       [ "$_state" = "$(cat "$_saved/applied" 2>/dev/null)" ]; then
      return
    fi
    while IFS= read -r -d '' _file; do
      rm -f "${_repo:?}/$_file"
    done < "$_saved/deleted"
    tar -xf "$_saved/files.tar" -C "$_repo" || return 1
    _kernel_repo_state "$_repo" "$_saved" > "$_saved/applied" 2>/dev/null || true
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
  _kernel_repo_state "$_repo" "$_saved" > "$_saved/applied" 2>/dev/null || true
  echo "$_id" > "$_saved/id"
}

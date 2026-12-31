# The kernels of all devices in kernels/, for work on the kernel patches. Sourced by make-source.sh.

_kernels="$_root/kernels"
_kernel_logs="$_build/all-kernels"
_kernel_list="$_kernel_logs/list"

# About what a kernel needs without its history: 1.4 GB of files and 0.3 GB for git
_kernel_size_mb=1700

# Downloads and patches the kernel $2 with the version $1 from the branch $4 of $3. Runs in a subshell.
# What we need to remember is in its .git, so deleting the folder is enough to get rid of it.
_make_kernel() {
  local _version="$1" _name="$2" _url="$3" _branch="$4" _dir="$_kernels/$1/$2" _ready _patch _repo _new _count=0
  _ready="$_dir/.git/foxirom-ready"
  _patched_list="$_dir/.git/foxirom-patched"
  _times_list="$_dir/.git/foxirom-times"
  _patch_log="$_kernel_logs/$_name.log"
  # make-patch.sh only knows the kernel of DEVICE
  _save_command="git diff"

  if [ -f "$_ready" ]; then
    _reset_patched_repos
  else
    [ "$UPDATE" = "1" ] || _die "Not downloaded yet (UPDATE=$UPDATE)"
    # Never got to the end of its download
    rm -rf "$_dir"
    git init -q "$_dir" || return 1
  fi
  if [ "$UPDATE" = "1" ]; then
    git -C "$_dir" fetch -q --no-tags "${_depth_args[@]}" "$_url" "refs/heads/$_branch" ||
      git -C "$_dir" fetch -q --no-tags "${_depth_args[@]}" "$_url" "refs/heads/$_branch" ||
      _die "Can't download $_branch of $_url"
    _new="$(git -C "$_dir" rev-parse FETCH_HEAD)" || return 1
    if [ "$(git -C "$_dir" rev-parse -q --verify HEAD)" != "$_new" ]; then
      git -C "$_dir" -c advice.detachedHead=false checkout -q --detach "$_new" || return 1
    fi
    touch "$_ready" || return 1
  fi

  _new="$(_makefile_version "$_dir/Makefile")"
  [ "$_new" = "$_version" ] || _die "The kernel is $_new, but LineageOS says $_version."
  while IFS='|' read -r _patch _repo; do
    _apply_patch "$_patch" "$_repo" || _die "Failed to apply ${_patch#"$_patch_dir"/}!"
    _count=$((_count + 1))
  done < <(_scan_patches "$_patch_dir/kernel/$_version/common" "$_dir")
  _restore_times
  [ "$_count" -gt 0 ] || _die "There are no patches in patches/kernel/$_version/common."
}

# $1 = empty for all, a kernel version, or a part of the name
_make_all_kernels() {
  local _version _name _url _branch _dir _free _missing=0 _failed="$_kernel_logs/failed" _selected
  mkdir -p "$_kernel_logs" "$_kernels" || exit 1
  _info "Getting the kernels of all devices"
  if [ "$UPDATE" = "1" ]; then
    python3 "$_scripts/lineage-devices.py" kernels "$LINEAGE_BRANCH" "$_rom" "$_kernel_list.new" ||
      _die "Can't find out which kernels there are!"
    mv "$_kernel_list.new" "$_kernel_list" || exit 1
  fi
  [ -f "$_kernel_list" ] || _die "The list of kernels was not downloaded yet, run it without UPDATE=0."
  # 6.1 is only that version, not 6.12
  _selected="$(awk -F'|' -v filter="$1" \
    'filter ~ /^[0-9]+\.[0-9]+$/ ? $1 == filter : index(tolower($2), tolower(filter))' "$_kernel_list")"
  [ -n "$_selected" ] || _die "No kernel matches '$1'. All of them are in ${_kernel_list#"$_root"/}."

  if [ "$UPDATE" = "1" ]; then
    while IFS='|' read -r _version _name _; do
      [ -f "$_kernels/$_version/$_name/.git/foxirom-ready" ] || _missing=$((_missing + 1))
    done <<< "$_selected"
    _free="$(df -Pm "$_kernels" | awk 'END {print $4}')"
    echo "$(wc -l <<< "$_selected") kernels, $_missing of them are new:" \
      "about $((_missing * _kernel_size_mb / 1000)) GB, $((_free / 1000)) GB are free"
    [ $((_missing * _kernel_size_mb)) -lt "$_free" ] ||
      _die "Not enough space. Get only some of them, like with --all-kernels=6.1"
  fi

  : > "$_failed"
  # Without this, the downloads would go on after Ctrl+C
  trap 'trap - INT; kill 0' INT
  while IFS='|' read -r _version _name _url _branch; do
    while [ "$(jobs -rp | wc -l)" -ge "$SYNC_JOBS" ]; do
      wait -n
    done
    : > "$_kernel_logs/$_name.log"
    {
      if (_make_kernel "$_version" "$_name" "$_url" "$_branch") >> "$_kernel_logs/$_name.log" 2>&1 </dev/null; then
        echo -e "${green}Ready${reset}  $_version/$_name"
      else
        echo "$_version/$_name" >> "$_failed"
        echo -e "${red}Failed${reset} $_version/$_name: $(tail -n 1 "$_kernel_logs/$_name.log")"
      fi
    } &
  done <<< "$_selected"
  wait
  trap - INT

  for _dir in "$_kernels"/*/*/; do
    _dir="${_dir%/}"
    [ ! -d "$_dir" ] || awk -F'|' -v dir="${_dir#"$_kernels"/}" '$1 "/" $2 == dir {found = 1} END {exit !found}' \
      "$_kernel_list" || echo -e "${yellow}No device uses this anymore, you can delete it:${reset} ${_dir#"$_root"/}"
  done
  [ ! -s "$_failed" ] ||
    _die "$(wc -l < "$_failed") kernels failed (the ROM is ready). Details: ${_kernel_logs#"$_root"/}/<name>.log"
  _info "$(wc -l <<< "$_selected") kernels are patched in ${_kernels#"$_root"/}/"
}

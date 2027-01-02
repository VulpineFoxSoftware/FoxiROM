# Build & Startup Optimizations

Technical reference for the startup, incremental build, and compilation speed optimizations across FoxiROM's build scripts and `patches/rom/build/`.

## 1. Environment & Persistence Rules

- **Storage & Memory Profile**:
  - Workspace `/mnt/VF/Development/FoxiROM` runs on a rotational `ext4` HDD (~3.2 TiB free) with 31 GiB system RAM (~27–29 GiB `MemAvailable` before a build) and 56 GiB swap.
  - Multi-threaded alphabetical `Lstat` or concurrent multi-file `ReadAt` causes severe HDD seek thrashing. Cold filesystem scans must sort `Lstat` targets by ascending inode (`st_ino`), and multi-gigabyte reads should remain sequential (`POSIX_FADV_SEQUENTIAL`).
- **Source Tree Persistence (`patches/` vs `lineage/`)**:
  - `./make-source.sh` manages `lineage/` and `kernel/` from `patches/`. Uncommitted modifications or unexported commits in patched repositories cause `_check_patched_repos` to abort (unless `DISCARD_CHANGES=1`), and `_sync_patches` resets any repository whose `git config foxirom.patchset` does not match `patches/`.
  - Every code change inside `lineage/` or `kernel/` must be exported via `./make-patch.sh <rom|device|kernel> <repo_path> <name>`, followed by `UPDATE=0 ./make-source.sh`.
- **Benchmarking a Pure 0-Step Incremental Build**:
  - `make-release.sh` sets `BUILD_NUMBER="${BUILD_NUMBER:-$(date +%s)}"`. Patch `0015` prevents Kati regeneration on `BUILD_NUMBER` changes, but updating `out/soong/build_number.txt` still rebuilds build-prop and image repack targets.
  - To benchmark pure no-op startup overhead:
    ```bash
    prev_bn="$(cat lineage/out/soong/build_number.txt)"
    UPDATE=0 ./make-source.sh && BUILD_NUMBER="$prev_bn" ./make-release.sh
    ```

---

## 2. Script & Incremental Workflow Optimizations

### `./make-source.sh`, `scripts/lib.sh`, `scripts/translations.py` (~3m30s -> 4.40s)

1. **Upstream Sync Detection (`_check_upstream`, `_prepare_tree_for_sync`)**:
   - Compares remote branch heads against `refs/foxirom/base` (falling back to `HEAD`) so locally patched repositories do not appear diverged upstream.
   - `_prepare_tree_for_sync` resets only repositories that `repo sync` is actually updating.
2. **Parallel Repo Verification & Per-Repo Patchset Stamp (`_check_patched_repos`, `_sync_patches`)**:
   - `_check_patched_repos` inspects all ~35 repositories listed in `build/patched-repos` concurrently (`ThreadPoolExecutor(16)`) for dirty working trees or commits ahead of `refs/foxirom/head`.
   - `_sync_patches` computes a per-repository SHA-256 over `<rel_patch_path>\0<raw_patch_bytes>` and stores it in `git config foxirom.patchset`. Repositories where `HEAD == refs/foxirom/head`, `refs/foxirom/base` exists, tracked `git status --porcelain --untracked-files=no` is clean, and `foxirom.patchset` matches are skipped without `git reset --hard` or `git am` (~130s -> <1s).
   - When a repository's patches do change, `git update-index -q --refresh` runs once per repository instead of once per patch, and `_commit_staged` clears `foxirom.patchset` until the full patch series for that repository finishes cleanly.
3. **Kernel Output Preservation**:
   - `make-source.sh` keeps `KERNEL_OUTPUT_REPO` (`prebuilts/qemu-kernel` for `sdk_phone_x86_64`) intact when it belongs to the active `$DEVICE` and `_has_kernel_patches` is true, cleaning only other devices' kernel output repositories so `make-release.sh` does not have to re-extract `files.tar`.
4. **In-Place Directory Sync (`_sync_dir_inplace` in `_add_microg`, `_add_apps`)**:
   - Syncs `microg/` -> `lineage/vendor/foxirom/microg` and `foxirom/` -> `lineage/vendor/foxirom/apps` in place without `rm -rf`, preserving directory inodes and `mtime`s so Soong's `Finder` does not re-walk or rewrite `out/.module_paths/files.db` (53 MB), and skips re-extracting `.aar` -> `classes.jar` when timestamps match.
5. **Single-Pass `_patchset_id` & `translations.py` Stamp**:
   - `_patchset_id` hashes all active patch files in one Python process instead of spawning ~170 `cat` subprocesses (preserving byte-identical SHA-256 output).
   - `scripts/translations.py` (`inject` + `_inject_stamp`) caches an input/output `(mtime_ns, size)` SHA-256 stamp plus console summary lines in `build/translations.stamp` (16.4s -> 0.19s).

### `./make-release.sh` & `scripts/lib.sh` (Pre-build ~80s -> <1s, Post-build 163s -> 0.02s)

1. **Parallel `_kernel_id` & Extraction Stamp (`_build_cached_kernel`, `_kernel_repo_state`)**:
   - Inspects the 49 repositories under `kernel/platform/kernel-6.12/` concurrently (`ThreadPoolExecutor(16)` with deterministic `pool.map` ordering) and skips `git diff HEAD` whenever `git status --porcelain` is empty, producing the exact same SHA-256 in 0.13s instead of 24.1s.
   - Records `build/kernels/$DEVICE/applied` (`deleted` + `files` `(size, mtime_ns)` hash) so unchanged cached kernels are not re-extracted from `files.tar`.
2. **Direct Cached Lunch Configuration (`build/lunch-$DEVICE-$BUILD_VARIANT.cache`)**:
   - Replaces `breakfast`, which invoked `check_product` under `eng` (spawning an extra `soong_ui --dumpvar-mode` pass that overwrote `out/soong/release-config/*`, including `args-*.txt`) and ran `roomservice.py`.
   - Caches `soong_ui.bash --dumpvars-mode` output keyed on `DEVICE|BUILD_VARIANT|aosp_target_release|_current_patchset|_sync_stamp|envsetup_stat` (verifying `out/soong/release-config/release_config-lineage_$DEVICE.vars` exists), and includes `TARGET_KERNEL_VERSION` and `TARGET_KERNEL_SOURCE` in `cached_vars` so `_check_used_kernel` needs no extra `soong_ui` invocation.
3. **Incremental Release Artifact Copy (`_copy_if_changed`)**:
   - Compares `stat -c '%s:%.9Y'` before `cp -p --reflink=auto` and skips recomputing `SHA256SUMS` when no `.zip`/`.img` artifact changed and `SHA256SUMS` is already populated (163s -> 0.02s).
4. **Skip Unreachable Rust Clippy Rules (`SOONG_DISABLE_CLIPPY`)**:
   - Exports `SOONG_DISABLE_CLIPPY="${SOONG_DISABLE_CLIPPY:-true}"`, omitting ~430 MB of unreachable `clippy` rules from Soong's `.ninja` shards.

---

## 3. Build System Patches (`patches/rom/build/`)

### Blueprint & Make

- `blueprint/0001-Limit-the-memory-use-of-soong_build.patch`: Caps `soong_build` peak Go heap usage so analysis and `.ninja` generation stay within RAM without heavy swap thrashing.
- `blueprint/0002-Shrink-generated-ninja-manifests.patch`: Enables compact `.ninja` emission on main Soong manifests (`!bootstrap.ninja`, unless `SOONG_NINJA_VERBOSE=true`), omitting comments, blank lines, `tags=` bindings, empty non-reserved rule-arg scoped bindings, and 80-column `$\n` line continuations while compacting variable/scoped assignment whitespace.
- `make/0001-Only-expand-the-exported-flags-which-are-used.patch`: Avoids expanding unused exported Make flags during Kati evaluation.
- `make/0002-Use-the-same-Java-flags-as-Soong.patch`: Aligns Make's JVM flags with Soong's tuned flags.
- `make/0003-Prune-unreachable-Kati-ninja-targets.patch`: Defines `_foxirom_kati_roots` in `core/main.mk` (rooting standard ROM/image/OTA/emulator targets plus `SOONG_HOST_INSTALL_TARGETS` and Make host targets) and omits `clean-*`, `MODULES-IN-*`, and `.KATI_TAGS` under `FOXIROM_SLIM_KATI=true`, shrinking `out/build-<product>.ninja` from ~1.08 GiB to ~69 MiB (-94%).

### Soong Compilation & Incremental Patches (`0001`, `0007`–`0019`)

- `soong/0001-Don-t-build-the-ART-test-APEX.patch`: Skips building unneeded ART test APEX targets.
- `soong/0007-Use-only-the-fast-compiler-of-Java-for-short-steps.patch`: Uses `-XX:TieredStopAtLevel=1` (C1 only) for short-lived Java build tools (`javac`, metalava, signapk, etc.).
- `soong/0008-Don-t-let-Kati-stay-on-a-slow-CPU-core.patch`: Prevents `ckati` from being pinned or stranded on efficiency/slow cores.
- `soong/0009-Run-R8-with-Java-25-and-the-parallel-GC.patch`: Runs R8 on JDK 25 with `-XX:+UseParallelGC` for higher throughput and lower GC overhead.
- `soong/0010-Start-kotlinc-faster-with-an-AOT-cache.patch`: Uses JDK AOT/CDS caches to reduce `kotlinc` JVM startup latency.
- `soong/0011-Don-t-let-kapt-read-the-code-inside-of-functions.patch`: Skips parsing method bodies during `kapt` stub generation.
- `soong/0012-Let-apps-share-the-libraries-of-another-APK.patch`: Shared library APK (`org.foxirom.common`) support so system apps compile and link against one shared copy of AndroidX/Compose/Material/Kotlin instead of bundling duplicates.
- `soong/0013-Reduce-memory-pressure-before-Kati-and-Ninja.patch`: Releases memory and trims page pressure before launching Kati and Ninja/Siso.
- `soong/0014-Speed-up-kotlinc-with-ParallelGC.patch`: Enables `-XX:+UseParallelGC` for `kotlinc`.
- `soong/0015-Avoid-Kati-regeneration-on-BUILD_NUMBER-change.patch`: Decouples Kati regeneration from `BUILD_NUMBER` changes on incremental builds.
- `soong/0016-Speed-up-bootstrap-blueprint.patch`: Speeds up Blueprint/Soong bootstrap checks prior to `soong_build`.
- `soong/0017-Speed-up-Finder-and-Siso-startup.patch`: Inode-sorted `Finder`, built-in `soong_ui` Watchman `SISO_FSMONITOR`, interactive Siso fast-paths, and verified `user.siso.sha256` `.ninja` xattrs (detailed below).
- `soong/0018-Skip-crunching-on-aapt2.patch`: Splits `.9.png` paths from regular resources in `java/aapt2.go` and passes `--no-crunch` on all non-9-patch `aapt2 compile` shards, avoiding redundant PNG recompression during resource compilation.
- `soong/0019-Shrink-Soong-and-Kati-ninja-manifests.patch`: Inlines Ninja-escaped `moduleDesc`/`moduleDescSuffix` into `params.Description` (~336k fewer top-level Ninja variables), exports `SOONG_HOST_INSTALL_TARGETS` in `installs-<product>.mk`, omits `--gen_all_targets` in `ckati` (`FOXIROM_SLIM_KATI=true`) on standard ROM goals with automatic `-all` fallback for custom CLI targets, and configures Siso's `GOGC=30` / `GOMEMLIMIT=14GiB` defaults in `ui/build/ninja.go` so Siso's ~9.5 GiB live heap does not double into swap.

---

## 4. Deep Dive: Patch `0017-Speed-up-Finder-and-Siso-startup.patch`

Modified/added files in `lineage/build/soong`: `cmd/soong_ui/main.go`, `finder/finder.go`, `ui/build/Android.bp`, `ui/build/build.go`, `ui/build/ninja.go`, `ui/build/siso_fsmonitor.go`, `ui/build/siso_fsmonitor_linux.go`, `ui/build/siso_fsmonitor_darwin.go`, `ui/build/siso_fsmonitor_test.go`.

1. **Inode-Sorted `Finder` (`finder/finder.go`)**:
   - `startFromExternalCache` loads all cached blocks from `out/.module_paths/files.db` (~452,165 directories), sorts all directory `Lstat` targets globally by cached `node.Inode` ascending, `Lstat`s them across worker goroutines via an atomic cursor, and then constructs the block `pathMap` trees in parallel (eliminates ~47s of cold random HDD seeks).
2. **Preserve Top-Level Ninja File Timestamps (`ui/build/build.go`)**:
   - Uses `writeValueIfChanged` for `out/combined-<product>.ninja` and `out/last_kati_suffix` so no-op runs do not bump their `mtime`s or invalidate Siso's `hashfs`.
3. **Built-in `SISO_FSMONITOR` Watchman Protocol (`cmd/soong_ui/main.go`, `ui/build/siso_fsmonitor*.go`)**:
   - Without `SISO_FSMONITOR`, Siso's `SetState` spawns 32 goroutines calling `os.Lstat` in alphabetical path order across ~639k entries in `out/.siso_fs_state`, taking **3m30.7s (211s)** on HDD.
   - `soong_ui` creates symlink `out/soong/.watchman/watchman -> ../../soong_ui`. When invoked as `watchman`, `main.go` dispatches to `build.RunSisoWatchmanCLI`, handling `watch-list`, `clock <root>`, and `since <root> <prevClock>`.
   - `StartSisoStartupOptimizer` runs concurrently with Kati: gunzips and wire-parses `out/.siso_fs_state` (~250k source entries + ~389k `out/` entries), loads path-to-inode cache `out/soong/.siso_inode_cache` (magic `SISOIC01`), and `Lstat`s source entries in ascending inode order.
   - `FinishBeforeNinja` `Lstat`s `out/` entries in ascending inode order after Kati/cleans finish, writes `out/soong/.watchman/since.json`, updates `.siso_inode_cache`, and exports `SISO_FSMONITOR` and `SISO_WATCHMAN_{ROOT,CLOCK,PREV_CLOCK,STATE}`.
   - **Verified Siso `hashfs` Entry Comparison Invariants** (confirmed by disassembling `lineage/prebuilts/siso/linux-x86/siso`, Go 1.26.1):
     - **Regular files (`hasDigest`)**: unchanged iff `S_IFREG && mt == e.mtime && st.Size == e.size && ((st.Mode&0111 != 0) == e.isExec)`.
     - **Symlinks (`target != ""`)**: Siso runs `os.Readlink` in `initSymlink` and treats `mt <= e.mtime` as `entryEqLocal` when target matches; report changed iff `ftype != S_IFLNK || mt > e.mtime`.
     - **Directories**: unchanged iff `S_IFDIR && mt == e.mtime`.
   - **Result**: Siso `SetState` dropped from **211s** to **1.05s** (`watchman since`: 1.9ms, `update from disk`: ~0ms, `hashfs becomes ready`: 3.4µs; the 1.05s is pure in-memory `storeDirs`/`storeNonDirs`).
4. **Interactive Fast-Paths & `.ninja` SHA-256 Xattrs (`ui/build/ninja.go`)**:
   - Passes `--batch=false` (unless overridden in `ninjaArgs`/`NINJA_ARGS`/`NINJA_EXTRA_ARGS`) because `soong_ui` connects Siso stdout to `.ninja_fifo` (`is_terminal=false`), which would otherwise default Siso to batch mode and disable `fast_nop`, `fast_local`, `fast_last_failure`, and `fast_exit`.
   - Passes `--fs_digest_xattr=user.siso.sha256` on Linux and maintains verified 64-char hex SHA-256 digests in `user.siso.sha256` paired with `<mtime_ns>:<size>` in `user.siso.sha256.meta` across `out/soong/build.<product>.ninja` + shards, Kati `.ninja` files, and `out/combined-<product>.ninja` (~5.30 GiB across 14 files), eliminating Siso's ~36.5s `lazyCompute` re-read.

import concurrent.futures
import os
import subprocess
import sys

WORKERS = min(32, max(16, (os.cpu_count() or 4) * 4))

def abs_repo(root, raw):
    return raw if raw.startswith("/") else os.path.join(root, raw)

def read_list_file(path):
    if not os.path.isfile(path):
        return []
    with open(path, encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip()]

def save_times_for_repos(repos, base_ref, head_ref, times_list):
    unused_flag = f"{times_list}-unused"
    if os.path.exists(unused_flag):
        return
    if not repos:
        try:
            os.unlink(f"{times_list}.new")
        except FileNotFoundError:
            pass
        return

    def scan_one(repo):
        if not os.path.exists(os.path.join(repo, ".git")):
            return []
        r_quiet = subprocess.run(
            ["git", "-C", repo, "--no-optional-locks", "diff", "--quiet", head_ref, "--"],
            stderr=subprocess.DEVNULL
        )
        if r_quiet.returncode != 0:
            return []
        r_raw = subprocess.run(
            ["git", "-C", repo, "--no-optional-locks", "diff", "--raw",
             "--no-renames", "--no-abbrev", "--diff-filter=d", base_ref, head_ref],
            capture_output=True, text=True
        )
        if r_raw.returncode != 0 or not r_raw.stdout:
            return []
        out = []
        for line in r_raw.stdout.splitlines():
            meta, rel_file = line.split("\t", 1)
            blob = meta.split()[3]
            try:
                st = os.stat(os.path.join(repo, rel_file))
            except OSError:
                continue
            out.append(f"{st.st_mtime_ns / 1e9:.9f}|{blob}|{repo}|{rel_file}\n")
        return out

    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        entries = [line for sub in pool.map(scan_one, repos) for line in sub]

    new_path = f"{times_list}.new"
    with open(new_path, "w", encoding="utf-8") as f:
        f.writelines(entries)
    with open(unused_flag, "w", encoding="utf-8"):
        pass
    os.replace(new_path, times_list)

def reset_one_repo(repo, base_ref, head_ref, discard_changes):
    if not os.path.exists(os.path.join(repo, ".git")):
        return
    r = subprocess.run(
        ["git", "-C", repo, "--no-optional-locks", "rev-parse", "-q", "--verify", head_ref],
        capture_output=True, text=True
    )
    if r.returncode != 0:
        return
    ours = r.stdout.strip()
    r_anc = subprocess.run(
        ["git", "-C", repo, "--no-optional-locks", "merge-base", "--is-ancestor", ours, "HEAD"]
    )
    if r_anc.returncode == 0:
        if subprocess.run(["git", "-C", repo, "reset", "-q", "--hard", base_ref]).returncode != 0:
            sys.exit(1)
    elif discard_changes:
        if subprocess.run(["git", "-C", repo, "reset", "-q", "--hard"]).returncode != 0:
            sys.exit(1)
    for ref in (base_ref, head_ref):
        if subprocess.run(["git", "-C", repo, "update-ref", "-d", ref]).returncode != 0:
            sys.exit(1)
    subprocess.run(
        ["git", "-C", repo, "config", "--unset-all", "foxirom.patchset"],
        stderr=subprocess.DEVNULL
    )

def cmd_save_times(args):
    root, base_ref, head_ref, times_list = args[:4]
    raw = [line.strip() for line in sys.stdin if line.strip()]
    repos = [abs_repo(root, r) for r in raw]
    save_times_for_repos(repos, base_ref, head_ref, times_list)

def cmd_restore_times(args):
    times_list = args[0]
    unused_flag = f"{times_list}-unused"
    if not os.path.isfile(times_list):
        return
    with open(times_list, encoding="utf-8") as f:
        rows = [line.rstrip("\n").split("|", 3) for line in f if line.strip()]

    by_repo = {}
    for ts, blob, repo, rel_file in rows:
        by_repo.setdefault(repo, []).append((ts, blob, rel_file))

    def restore_repo(item):
        repo, items = item
        if not os.path.exists(os.path.join(repo, ".git")):
            return
        spec = "".join(f"HEAD:{rel}\n" for _, _, rel in items)
        r = subprocess.run(
            ["git", "-C", repo, "--no-optional-locks", "cat-file", "--batch-check=%(objectname)"],
            input=spec, capture_output=True, text=True
        )
        if r.returncode != 0:
            return
        actual_blobs = r.stdout.splitlines()
        for (ts, expected_blob, rel_file), actual_blob in zip(items, actual_blobs):
            if actual_blob == expected_blob:
                ns = int(round(float(ts) * 1e9))
                try:
                    os.utime(os.path.join(repo, rel_file), ns=(ns, ns), follow_symlinks=False)
                except OSError:
                    pass

    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(restore_repo, by_repo.items()))

    for p in (unused_flag, times_list):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass

def cmd_reset_repos(args):
    root, patched_list, base_ref, head_ref, times_list, discard_flag = args[:6]
    raw = read_list_file(patched_list)
    if not raw:
        if os.path.isfile(patched_list):
            with open(patched_list, "w", encoding="utf-8"):
                pass
        return
    repos = [abs_repo(root, r) for r in raw]
    save_times_for_repos(repos, base_ref, head_ref, times_list)
    discard = discard_flag == "1"
    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(lambda r: reset_one_repo(r, base_ref, head_ref, discard), repos))
    with open(patched_list, "w", encoding="utf-8"):
        pass

def cmd_prepare_sync(args):
    root, tree, patched_list, base_ref, head_ref, times_list, discard_flag = args[:7]
    targets = set(args[7:])
    tree = tree.rstrip("/")
    raw = read_list_file(patched_list)
    if not raw:
        return
    to_reset = []
    kept = []
    prefix = f"{tree}/"
    root_prefix = f"{root.rstrip('/')}/"
    for r in raw:
        abs_path = abs_repo(root, r)
        match = False
        if abs_path.startswith(prefix):
            if not targets:
                match = True
            elif abs_path[len(prefix):] in targets:
                match = True
        if match:
            to_reset.append(abs_path)
        else:
            kept.append(abs_path[len(root_prefix):] if abs_path.startswith(root_prefix) else abs_path)

    if not to_reset:
        return
    save_times_for_repos(to_reset, base_ref, head_ref, times_list)
    discard = discard_flag == "1"
    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(lambda r: reset_one_repo(r, base_ref, head_ref, discard), to_reset))
    with open(patched_list, "w", encoding="utf-8") as f:
        if kept:
            f.write("\n".join(kept) + "\n")

COMMANDS = {
    "save-times": cmd_save_times,
    "restore-times": cmd_restore_times,
    "reset-repos": cmd_reset_repos,
    "prepare-sync": cmd_prepare_sync,
}

COMMANDS[sys.argv[1]](sys.argv[2:])

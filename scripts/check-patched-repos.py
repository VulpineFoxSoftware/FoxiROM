import concurrent.futures
import os
import subprocess
import sys

root, patched_list, head_ref = sys.argv[1:4]
with open(patched_list, encoding="utf-8") as f:
    raw_repos = [line.strip() for line in f if line.strip()]

def resolve_git_dirs(repo):
    dot_git = os.path.join(repo, ".git")
    if os.path.isfile(dot_git):
        with open(dot_git, encoding="utf-8") as f:
            line = f.readline().strip()
        if not line.startswith("gitdir:"):
            return None, None
        git_dir = line[7:].strip()
        if not os.path.isabs(git_dir):
            git_dir = os.path.normpath(os.path.join(repo, git_dir))
    elif os.path.isdir(dot_git):
        git_dir = os.path.realpath(dot_git)
    else:
        return None, None

    commondir_file = os.path.join(git_dir, "commondir")
    if os.path.isfile(commondir_file):
        with open(commondir_file, encoding="utf-8") as f:
            rel_common = f.readline().strip()
        common_dir = rel_common if os.path.isabs(rel_common) else os.path.normpath(os.path.join(git_dir, rel_common))
    else:
        common_dir = git_dir
    return git_dir, common_dir

def read_ref(git_dir, common_dir, ref):
    if os.path.isdir(os.path.join(common_dir, "reftable")):
        return None
    for base in (git_dir, common_dir):
        ref_path = os.path.join(base, ref)
        if os.path.isfile(ref_path):
            with open(ref_path, encoding="utf-8") as f:
                val = f.read().strip()
            if val.startswith("ref: "):
                return read_ref(git_dir, common_dir, val[5:].strip())
            return val
    packed_refs = os.path.join(common_dir, "packed-refs")
    if os.path.isfile(packed_refs):
        target = f" {ref}"
        with open(packed_refs, encoding="utf-8") as f:
            for line in f:
                if line.startswith(("#", "^")):
                    continue
                line = line.rstrip("\n")
                if line.endswith(target) and len(line) == 40 + len(target):
                    return line[:40]
    return ""

def check_one(raw):
    repo = raw if raw.startswith("/") else os.path.join(root, raw)
    git_dir, common_dir = resolve_git_dirs(repo)
    if not git_dir:
        return ""
    ours = read_ref(git_dir, common_dir, head_ref)
    if ours is None:
        r = subprocess.run(["git", "-C", repo, "--no-optional-locks", "rev-parse", "-q", "--verify", head_ref],
                           capture_output=True, text=True)
        if r.returncode != 0:
            return ""
        ours = r.stdout.strip()
    elif not ours:
        return ""

    r_st = subprocess.run(
        ["git", "-C", repo, "--no-optional-locks", "status",
         "--porcelain=v2", "--branch", "--untracked-files=no"],
        capture_output=True, text=True
    )
    if r_st.returncode != 0:
        sys.exit(1)

    head = ""
    dirty = False
    for line in r_st.stdout.splitlines():
        if line.startswith("# branch.oid "):
            head = line[13:].strip()
        elif not line.startswith("#"):
            dirty = True
            break

    if not head or head == "(initial)":
        sys.exit(1)
    if dirty:
        return f"  {repo} (uncommitted edits)\n"
    if head != ours:
        r_anc = subprocess.run(["git", "-C", repo, "--no-optional-locks", "merge-base", "--is-ancestor", ours, head])
        if r_anc.returncode == 0:
            return f"  {repo} (own commits)\n"
    return ""

workers = min(32, max(16, (os.cpu_count() or 4) * 4))
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    results = list(pool.map(check_one, raw_repos))
sys.stdout.write("".join(results))


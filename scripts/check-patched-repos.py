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
    r_head = subprocess.run(["git", "-C",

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

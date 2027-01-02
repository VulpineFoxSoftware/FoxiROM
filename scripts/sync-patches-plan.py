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

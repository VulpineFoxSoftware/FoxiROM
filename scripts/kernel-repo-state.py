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

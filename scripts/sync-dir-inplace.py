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

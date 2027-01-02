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

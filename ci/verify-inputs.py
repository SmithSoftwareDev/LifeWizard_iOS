"""Match every archived build input to the checked-out Git tree, including modes."""
import hashlib
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1]).resolve(strict=True)
expected = set()
records = subprocess.check_output(["git", "ls-tree", "-r", "-z", "HEAD"])
for record in records.rstrip(b"\0").split(b"\0"):
    meta, path = record.split(b"\t", 1)
    mode, kind, oid = meta.split()
    rel = Path(path.decode())
    item = root / rel
    expected.add(rel)
    if kind != b"blob" or mode not in (b"100644", b"100755"):
        sys.exit("Unexpected object in source tree")
    if item.is_symlink() or item.resolve() != item or not item.is_file():
        sys.exit(f"Missing or redirected source {rel}")
    if bool(item.stat().st_mode & 0o111) != (mode == b"100755"):
        sys.exit(f"Mode changed for {rel}")
    data = item.read_bytes()
    actual = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest().encode()
    if actual != oid:
        sys.exit(f"Source changed for {rel}")
for name in ("Sources", "Tests", "ci", "notices"):
    for path in (root / name).rglob("*"):
        if path.is_symlink() or (path.is_file() and path.relative_to(root) not in expected):
            sys.exit(f"Unexpected build input {path.name}")
print(f"Verified {len(expected)} paths against the selected Git tree.")

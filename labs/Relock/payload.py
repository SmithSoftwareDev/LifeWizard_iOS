"""Pack only the already inspected device files. Exclude dates, owner and extended attributes."""
from pathlib import Path
import hashlib
import os
import re
import sys
import zipfile

app, output = map(Path, sys.argv[1:])
required = {"Info.plist", "PrivacyInfo.xcprivacy", "ProtectionLab"}
files = {p.name for p in app.iterdir()}
if app.name != "ProtectionLab.app" or not required <= files <= required | {"PkgInfo"}:
    sys.exit("Unexpected inventory")
with zipfile.ZipFile(output, "x") as z:
    for name in sorted(files):
        file = app / name
        executable = name == "ProtectionLab"
        if file.is_symlink() or not file.is_file() or os.access(file, os.X_OK) != executable:
            sys.exit("Invalid product file")
        data = file.read_bytes()
        if re.search(rb"(/Users/|/home/|/private/var/|/var/folders/|-----BEGIN [^\r\n]*KEY|github_pat_|gh[pousr]_[A-Za-z0-9]{30})", data, re.I):
            sys.exit("Unexpected path or sensitive string")
        item = zipfile.ZipInfo("ProtectionLab.app/" + name)
        item.create_system = 3
        item.external_attr = (0o100755 if executable else 0o100644) << 16
        z.writestr(item, data, compress_type=zipfile.ZIP_DEFLATED)
print("Verified device archive sha256", hashlib.sha256(output.read_bytes()).hexdigest())

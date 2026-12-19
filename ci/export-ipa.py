"""Package the already inspected device build, preserving file bytes and Unix modes."""
from hashlib import sha256
from pathlib import Path
import os
import subprocess
import stat
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED

def export(app, destination):
    if not app.is_dir() or app.is_symlink() or destination.exists():
        raise ValueError("Missing app, redirected input, or output already exists")
    subprocess.run([sys.executable, str(Path(__file__).with_name("verify-app-icon.py")), "--app", str(app)], check=True)
    with TemporaryDirectory(dir=destination.parent) as temporary:
        archive = Path(temporary) / "export.ipa"
        entries = {}
        with ZipFile(archive, "x", ZIP_DEFLATED) as output:
            for path in [app, *sorted(app.rglob("*"))]:
                mode = path.lstat().st_mode
                if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
                    raise ValueError(f"Unexpected filesystem object: {path}")
                name = (Path("Payload/LifeWizard.app") / path.relative_to(app)).as_posix()
                output.write(path, name)
                entries[name + ("/" if path.is_dir() else "")] = path
        with ZipFile(archive) as check:
            if check.testzip() or sorted(check.namelist()) != sorted(entries):
                raise ValueError("IPA member list or CRC failed verification")
            for name, path in entries.items():
                info = check.getinfo(name)
                if stat.S_IMODE(info.external_attr >> 16) != stat.S_IMODE(path.stat().st_mode):
                    raise ValueError(f"Mode mismatch: {name}")
                if path.is_file() and sha256(check.read(name)).digest() != sha256(path.read_bytes()).digest():
                    raise ValueError(f"Byte mismatch: {name}")
        subprocess.run([sys.executable, str(Path(__file__).with_name("verify-app-icon.py")), "--ipa", str(archive)], check=True)
        os.link(archive, destination)

if __name__ == "__main__":
    export(Path(sys.argv[1]), Path(sys.argv[2]))

import hashlib
import json
import pathlib
import plistlib
import re
import shutil
import sys

root = pathlib.Path(sys.argv[1])
source = root / "source"
generated = source / "xtool/.xtool-tmp"
project = generated / "LifeWizard.xcodeproj/project.pbxproj"
plist = generated / "LifeWizard/Info.plist"
approved = source / "Sources/LifeWizard/Resources/AppIcon.png"
catalog = generated / "LifeWizard/Assets.xcassets"
appicon = catalog / "AppIcon.appiconset"
expected = "4029c5ceb71c5045cd606832965d1e0c31ceb413abe1756c6043ec38f0b72fd9"

def require(condition, message):
    if not condition:
        raise SystemExit("Native icon setup refused: " + message)

def transform_project(p):
    def replace_count(old, new, count):
        nonlocal p
        require(p.count(old) == count, "unexpected project structure for " + repr(old))
        p = p.replace(old, new)

    raw = "../../Sources/LifeWizard/Resources/AppIcon.png"
    require(p.count(raw) == 6, "expected six references to original icon")
    require("ASSETCATALOG_COMPILER_APPICON_NAME" not in p, "app icon build setting already present")
    require("PBXResourcesBuildPhase" not in p, "unexpected existing resources phase")

    replace_count(
        "path = " + raw + "; sourceTree = SOURCE_ROOT;",
        'lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = "<group>";',
        1,
    )
    replace_count(raw, "Assets.xcassets", 5)
    for field in ('dstPath = "";', 'dstSubfolderSpec = 7;', 'name = "Copy Root Resources";'):
        p, n = re.subn(r"(?m)^[ \t]*" + re.escape(field) + r"[ \t]*\n", "", p)
        require(n == 1, "unexpected copy phase field " + field)
    replace_count("PBXCopyFilesBuildPhase", "PBXResourcesBuildPhase", 3)
    replace_count("Copy Root Resources", "Resources", 4)
    p, n = re.subn(
        r"(?m)^([ \t]*)INFOPLIST_FILE = LifeWizard/Info\.plist;",
        r"\1ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n\1INFOPLIST_FILE = LifeWizard/Info.plist;",
        p,
    )
    require(n == 2, "expected exactly two app-target configurations")
    require(p.count("isa = PBXResourcesBuildPhase;") == 1, "expected exactly one resource compilation phase")
    require(raw not in p and "Copy Root Resources" not in p, "raw icon copy references remain")
    return p

require(hashlib.sha256(approved.read_bytes()).hexdigest() == expected, "approved PNG hash mismatch")
require(not catalog.exists(), "generated asset catalog already exists")
p = transform_project(project.read_text())
info = plistlib.loads(plist.read_bytes())
require(info.get("CFBundleIdentifier") == "org.smithsoftware.lifewizard.iloader-test", "wrong bundle identifier")
require(info.get("CFBundleIconFile") == "AppIcon", "unexpected legacy icon metadata")
require("CFBundleIcons" not in info, "existing compiled icon metadata is unexpected")
del info["CFBundleIconFile"]

backup = root / "original-generated-wrapper"
backup.mkdir()
shutil.copy2(project, backup / "project.pbxproj")
shutil.copy2(plist, backup / "Info.plist")
appicon.mkdir(parents=True)
(catalog / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
(appicon / "Contents.json").write_text(json.dumps({
    "images": [{"filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
    "info": {"author": "xcode", "version": 1},
}, indent=2) + "\n")
shutil.copy2(approved, appicon / "AppIcon.png")
require(hashlib.sha256((appicon / "AppIcon.png").read_bytes()).hexdigest() == expected, "asset-catalog PNG differs")
project.write_text(p)
with plist.open("wb") as f:
    plistlib.dump(info, f, sort_keys=False)
print("Native AppIcon asset catalog configured from exact approved PNG:", expected)

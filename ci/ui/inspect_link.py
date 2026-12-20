"""One-use inspection of the unmodified UI Debug host. No raw tool output."""
import json
from pathlib import Path
import platform
import re
import subprocess
import sys

root = Path(sys.argv[1])
architectures = ("arm64", "x86_64")
targets = ("LifeWizard-App", "LifeWizardUITests", "LifeWizard")
fields = ("ARCHS", "ONLY_ACTIVE_ARCH", "EXCLUDED_ARCHS", "CURRENT_ARCH", "NATIVE_ARCH_ACTUAL",
          "CONFIGURATION", "PLATFORM_NAME", "SDK_NAME", "ENABLE_DEBUG_DYLIB", "MACH_O_TYPE")
flags = set(architectures + ("YES","NO","Debug","Release","iphonesimulator","iphonesimulator26.2",
                             "undefined_arch","mh_execute","mh_bundle","mh_object","staticlib"))
rows = {}


def safe(value):
    return value if value in flags else "other"


def emit(*values):
    rows[values] = None


def settings():
    emit("host", safe(platform.machine()))
    for line in (root / "destinations").read_text().splitlines():
        if sys.argv[2] in line and "iOS Simulator" in line:
            for a in architectures:
                if re.search(r"arch:\s*" + a, line):
                    emit("destination", a)
    for name in ("settings", "package"):
        try:
            data = json.loads((root / name).read_bytes())
        except ValueError:
            emit(name, "unavailable")
            continue
        if not isinstance(data, list):
            emit(name, "unavailable")
            continue
        for item in data:
            target = item.get("target")
            if target in targets:
                options = item["buildSettings"]
                for key in fields:
                    value = str(options.get(key, "")).split()
                    emit(name, target, key, *(list(map(safe, value[:3])) or ["unset"]))
    data = json.loads((root / "project").read_bytes())
    objects = data["objects"]
    app, = [v for v in objects.values() if v.get("productType") == "com.apple.product-type.application"]
    ui, = [v for v in objects.values() if v.get("productType") == "com.apple.product-type.bundle.ui-testing"]
    emit("ui-depends-on-app", any(objects.get(objects[k].get("target"), {}) == app for k in ui["dependencies"]))
    for key in app["buildPhases"]:
        phase = objects[key]
        for entry in phase.get("files", []):
            obj = objects[entry]
            if phase["isa"] == "PBXFrameworksBuildPhase":
                emit("links-package", objects.get(obj.get("productRef"), {}).get("productName") == "LifeWizard")
            if phase["isa"] == "PBXSourcesBuildPhase":
                emit("empty-c", objects.get(obj.get("fileRef"), {}).get("path") == "empty.c")


def command(*args):
    r = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return r.stdout if not r.returncode else ""


def link():
    base = root / "DerivedData/Build"
    lines = (root / "compile").read_text(errors="replace").splitlines()
    for line in lines:
        if re.search(r"Undefined symbols? (for architecture )?.*_main\b", line):
            emit("undefined-main")
        if '"_main", referenced from' in line or "implicit entry/start for main executable" in line:
            emit("main-reference")
        if "Undefined symbols for architecture" in line:
            for a in architectures:
                if a in line:
                    emit("undefined", a)
        if "LifeWizard" in line and "SwiftDriver" in line and " normal " in line:
            for a in architectures:
                if a in line:
                    emit("swift-driver", "ui" if "LifeWizardUITests" in line else "package", a)
        if "Ld " in line and "in target 'LifeWizard-App'" in line:
            emit("host-link", "dylib" if ".debug.dylib" in line else "executable")
        for a in architectures:
            if a + "-apple-ios" not in line or "-simulator" not in line:
                continue
            if " -module-name LifeWizard " in line and "swift" in line:
                emit("swift-package", a, "renamed-entry", "-entry-point-function-name" in line,
                     "parse-as-library", "-parse-as-library" in line)
            if " -module-name LifeWizardUITests " in line:
                emit("swift-ui", a)
            if "LifeWizard-App.build/" in line and " -filelist " in line and "clang" in line:
                emit("host-ld", a, "debug-dylib", ".debug.dylib" in line,
                     "product-on-command", "LifeWizard.o" in line, "has-filelist", "LinkFileList" in line)
    for file in base.rglob("*.LinkFileList"):
        if "LifeWizard" not in file.name or "Debug-iphonesimulator" not in str(file):
            continue
        entries = file.read_text(errors="replace").splitlines()
        for a in architectures:
            if a not in file.parts:
                continue
            role = "app" if "LifeWizard-App.build" in file.parts else "ui" if "LifeWizardUITests.build" in file.parts else "package"
            emit("filelist", role, a, "package", any("LifeWizard.o" in l for l in entries),
                 "appObject", any("LifeWizardApp.o" in l for l in entries),
                 "empty-c", any("empty.o" in l for l in entries))
    names = ("LifeWizardApp.o", "LifeWizard.o", "LifeWizard-App", "LifeWizard-App.debug.dylib", "libLifeWizard.a")
    for file in base.rglob("*"):
        if file.name not in names or "Debug-iphonesimulator" not in str(file) or not file.is_file():
            continue
        archs = command("xcrun", "lipo", "-archs", file).split()
        for a in architectures:
            if a not in archs:
                continue
            nm = command("xcrun", "nm", "-arch", a, "-U", file)
            emit("object", file.name, "product" if "Products" in file.parts else "intermediate", a,
                 "read", bool(nm), "main", bool(re.search(r"\b[Tt] _main$", nm, re.M)),
                 "debug-entry", "debug_main_executable" in nm, "swift-app", "LifeWizardApp" in nm)


if sys.argv[3] == "settings":
    settings()
else:
    link()
report = "\n".join("UI_PROBE " + json.dumps(row) for row in rows)
if len(report) > 15000 or not re.fullmatch(r'[\w "\[\],.\n-]+', report, re.ASCII):
    sys.exit(1)
print(report)

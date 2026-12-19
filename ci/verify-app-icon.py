#!/usr/bin/env python3
"""Fail closed unless an iOS app or IPA contains the configured primary icon."""
import argparse
import plistlib
from pathlib import Path
import sys
import zipfile

ICON_NAME = "AppIcon"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_info(info):
    icons = info.get("CFBundleIcons")
    require(isinstance(icons, dict), "CFBundleIcons metadata is missing")
    primary = icons.get("CFBundlePrimaryIcon")
    require(isinstance(primary, dict), "primary icon metadata is missing")
    require(primary.get("CFBundleIconName") == ICON_NAME, "primary icon name is not AppIcon")
    files = primary.get("CFBundleIconFiles")
    require(files == ["AppIcon60x60"], "unexpected native iPhone primary icon filenames")
    ipad = info.get("CFBundleIcons~ipad")
    require(isinstance(ipad, dict), "native iPad icon metadata is missing")
    ipad_primary = ipad.get("CFBundlePrimaryIcon")
    require(isinstance(ipad_primary, dict), "native iPad primary icon is missing")
    require(ipad_primary.get("CFBundleIconName") == ICON_NAME, "wrong iPad icon name")
    require(ipad_primary.get("CFBundleIconFiles") == ["AppIcon60x60", "AppIcon76x76"],
            "unexpected native iPad primary icon filenames")


NATIVE_FILES = ("AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png")


def verify_png(data):
    require(len(data) > 32 and data.startswith(b"\x89PNG\r\n\x1a\n"),
            "native icon bitmap is missing or not a PNG")


def verify_app(app):
    require(app.is_dir() and not app.is_symlink(), "app bundle is missing or redirected")
    plist_path = app / "Info.plist"
    require(plist_path.is_file() and not plist_path.is_symlink(), "Info.plist is missing or redirected")
    verify_info(plistlib.loads(plist_path.read_bytes()))
    assets = app / "Assets.car"
    require(assets.is_file() and not assets.is_symlink() and assets.stat().st_size > 0,
            "compiled asset catalog Assets.car is missing")
    for name in NATIVE_FILES:
        bitmap = app / name
        require(bitmap.is_file() and not bitmap.is_symlink(), "native icon file missing or redirected: " + name)
        verify_png(bitmap.read_bytes())


def verify_ipa(ipa):
    require(ipa.is_file() and not ipa.is_symlink(), "IPA is missing or redirected")
    with zipfile.ZipFile(ipa) as archive:
        require(archive.testzip() is None, "IPA CRC check failed")
        names = archive.namelist()
        plist_names = [name for name in names if name.startswith("Payload/") and
                       name.count("/") == 2 and name.endswith("/Info.plist")]
        require(len(plist_names) == 1, "IPA must contain exactly one top-level application")
        plist_name = plist_names[0]
        verify_info(plistlib.loads(archive.read(plist_name)))
        prefix = plist_name[:-len("Info.plist")]
        assets_name = prefix + "Assets.car"
        require(assets_name in names and archive.getinfo(assets_name).file_size > 0,
                "packaged compiled asset catalog is missing")
        for name in NATIVE_FILES:
            entry = prefix + name
            require(names.count(entry) == 1, "native icon missing/duplicated in IPA: " + name)
            verify_png(archive.read(entry))


def main():
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--app", type=Path)
    group.add_argument("--ipa", type=Path)
    args = parser.parse_args()
    try:
        verify_app(args.app) if args.app else verify_ipa(args.ipa)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        print(f"App icon verification failed: {error}", file=sys.stderr)
        return 1
    print("Primary AppIcon metadata and compiled asset catalog verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

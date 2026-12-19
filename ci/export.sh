#!/bin/bash
# Internal step of apple.sh. The workflow requires the functional jobs before export.
set -euo pipefail
export LC_ALL=C
handoff=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$1" && pwd -P)
cd "$root/source"
bundle_id=org.smithsoftware.lifewizard.iloader-test
ipa_name=LifeWizard-unsigned.ipa
ipa="$root/$ipa_name"
resume=$(mktemp -d "$root/verification.XXXXXXXX")
[[ ! -e "$ipa" && ! -L "$ipa" ]]
grep -Fx '** BUILD SUCCEEDED **' "$root/device-build.log"
grep -E 'CompileAssetCatalogVariant.*LifeWizard-App\.app.*LifeWizard/Assets\.xcassets' "$root/device-build.log" > "$resume/asset-compilation.txt"
grep -E 'actool.*LifeWizard/Assets\.xcassets.*--app-icon AppIcon([[:space:]]|$)' "$root/device-build.log" >> "$resume/asset-compilation.txt"
python3 - "$root" <<'PY_SOURCE_ICON'
from pathlib import Path
import hashlib, json, sys
root = Path(sys.argv[1])
catalog = root / "source/xtool/.xtool-tmp/LifeWizard/Assets.xcassets/AppIcon.appiconset"
expected = "4029c5ceb71c5045cd606832965d1e0c31ceb413abe1756c6043ec38f0b72fd9"
for p in (root / "source/Sources/LifeWizard/Resources/AppIcon.png", catalog / "AppIcon.png"):
    if p.is_symlink() or hashlib.sha256(p.read_bytes()).hexdigest() != expected:
        raise SystemExit("Approved icon mismatch: " + str(p))
info = json.loads((catalog / "Contents.json").read_text())
if info.get("images") != [{"filename":"AppIcon.png","idiom":"universal","platform":"ios","size":"1024x1024"}]:
    raise SystemExit("Unexpected catalog Contents.json")
print("Exact approved PNG and native catalog verified.")
PY_SOURCE_ICON
app="$root/DeviceApp/Build/Products/Release-iphoneos/LifeWizard-App.app"
plist="$app/Info.plist"
plutil -lint "$plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == "$bundle_id" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleSupportedPlatforms:0' "$plist")" == iPhoneOS ]]
exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")
[[ -n "$exe" && "$exe" != */* && -x "$app/$exe" ]]
[[ "$(xcrun lipo -archs "$app/$exe")" == arm64 ]]
xcrun vtool -show-build "$app/$exe" > "$resume/platform.txt"
grep -Eq 'platform IOS[[:space:]]*$' "$resume/platform.txt"
[[ -z "$(find "$app" \( -name '*.mobileprovision' -o -name _CodeSignature \) -print -quit)" ]]
export LC_ALL=C
for subject in "$app" "$app/$exe"; do
  log="$resume/unsigned-$(basename "$subject").txt"
  rc=0
  codesign -d "$subject" > "$log" 2>&1 || rc=$?
  [[ "$rc" == 1 ]]
  grep -Fx "$subject: code object is not signed at all" "$log"
  if grep -Fvx -e "$subject: code object is not signed at all" -e 'In architecture: arm64' "$log"; then exit 1; fi
done
python3 - "$app" <<'PY_VERIFY'
from pathlib import Path
import sys
for name in ("KJV1769.json", "KJV1769-LICENSE.txt"):
    actual, = Path(sys.argv[1]).rglob(name)
    if actual.read_bytes() != (Path("Sources/LifeWizard/Resources") / name).read_bytes():
        raise SystemExit("Packaged resource mismatch")
PY_VERIFY
[[ -z "$(find "$app" \( -name '*.gguf' -o -name '*.safetensors' -o -name '*.mlmodelc' \) -print -quit)" ]]
plutil -p "$plist" > "$resume/built-info-plist.txt"
find "$app" \( -name Assets.car -o -iname '*AppIcon*' \) -print > "$resume/built-icon-files.txt"
python3 "$handoff/verify-app-icon.py" --app "$app"
python3 "$handoff/verify-mlx-build.py" "$app" "$exe" "$root/DeviceApp" "$root/device-build.log" "$resume"
python3 "$handoff/export-ipa.py" "$app" "$ipa"
python3 "$handoff/verify-app-icon.py" --ipa "$ipa"
(cd "$root" && shasum -a 256 "$ipa_name" | tee IPA.sha256)
ls -lh "$ipa"

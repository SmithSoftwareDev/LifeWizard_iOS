#!/bin/bash
# Run from the extracted project directory on a Mac. No signing or installation.
set -euo pipefail
shasum -a 256 -c SHA256SUMS
xcodebuild -version
test "$(xcodebuild -version | head -1)" = 'Xcode 26.2'
result=${PROTECTION_EVIDENCE_DIR:-$(mktemp -d)}
mkdir -p "$result"
echo "Unsigned build evidence: $result"
build_target() {
  local sdk=$1
  dest='generic/platform=iOS Simulator'
  platform=iPhoneSimulator
  platform_id=7
  arch=(ONLY_ACTIVE_ARCH=NO)
  if [[ $sdk == iphoneos ]]; then
    dest='generic/platform=iOS'
    platform=iPhoneOS
    platform_id=2
    arch=(ARCHS=arm64)
  fi
  xcrun --sdk "$sdk" --show-sdk-version | grep -Fx 26.2
  xcodebuild -project ProtectionLab.xcodeproj -scheme ProtectionLab -configuration Release \
    -sdk "$sdk" -destination "$dest" -derivedDataPath "$build_root/$sdk" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO ENABLE_DEBUG_DYLIB=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO SWIFT_SERIALIZE_DEBUGGING_OPTIONS=NO "${arch[@]}" build 2>&1 | tee "$result/$sdk.log"
  app="$build_root/$sdk/Build/Products/Release-$sdk/ProtectionLab.app"
  diag="$result/$sdk-signing"
  mkdir -p "$diag"
  # Always collect every diagnostic before interpreting any of them.
  for target in bundle executable; do
    object="$app"
    if [[ $target == executable ]]; then object="$app/ProtectionLab"; fi
    set +e
    codesign -dvv "$object" >"$diag/$target.details" 2>&1
    echo "$?" >"$diag/$target.status"
    codesign --verify --verbose=2 "$object" >"$diag/$target.verify" 2>&1
    echo "$?" >"$diag/$target.verify-status"
    codesign -d --entitlements - "$object" >"$diag/$target.entitlements" 2>"$diag/$target.ent-stderr"
    echo "$?" >"$diag/$target.ent-status"
    set -e
  done
  otool -l "$app/ProtectionLab" >"$diag/macho.txt" 2>"$diag/macho.stderr" || {
    echo "Mach-O diagnostic unavailable" >&2; exit 1;
  }
  if find "$app" -name '*.mobileprovision' -o -name '*.provisionprofile' | grep -q .; then
    echo "Unexpected provisioning profile" >&2; exit 1
  fi
  plutil -p "$app/Info.plist" | tee "$result/$sdk-info.txt"
  python3 - "$app" "$platform" <<'PY'
import pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1])
info = plistlib.loads((app/'Info.plist').read_bytes())
if (info.get('CFBundleIdentifier') != 'org.smithsoftware.protectionlab'
    or info.get('CFBundleExecutable') != 'ProtectionLab'
    or info.get('CFBundleSupportedPlatforms') != [sys.argv[2]]):
    sys.exit('Unexpected compiled product identity or platform')
for key in ('UIBackgroundModes','UIFileSharingEnabled','LSSupportsOpeningDocumentsInPlace','CFBundleURLTypes','CFBundleDocumentTypes'):
    if info.get(key): sys.exit('Unexpected Info.plist capability: '+key)
entries = sorted(str(p.relative_to(app)) for p in app.rglob('*'))
print('Bundle inventory:', entries)
if (info.get('CFBundleDisplayName') != 'Protection Lab 2' or info.get('CFBundleVersion') != '2'
    or info.get('CFBundleShortVersionString') != '2.0' or info.get('UIDeviceFamily') != [1]):
    sys.exit('Unexpected probe version, device or display name')
if plistlib.loads((app/'PrivacyInfo.xcprivacy').read_bytes()) != plistlib.loads(pathlib.Path('PrivacyInfo.xcprivacy').read_bytes()):
    sys.exit('Privacy manifest mismatch')
if any(p.is_symlink() or not p.is_file() for p in app.rglob('*')) or set(entries) - {'ProtectionLab','Info.plist','PkgInfo','PrivacyInfo.xcprivacy'}:
    sys.exit('Unexpected bundle entry; inspect before proceeding')
PY
  executable="$app/ProtectionLab"
  read -r -a slices <<< "$(lipo -archs "$executable")"
  if [[ $sdk == iphoneos ]]; then test "${slices[*]}" = arm64; fi
  test "${#slices[@]}" -ge 1
  test "${#slices[@]}" -le 2
  if [[ ${#slices[@]} == 2 ]]; then test "${slices[0]}" != "${slices[1]}"; fi
  for slice in "${slices[@]}"; do
    thin="$build_root/$sdk-$slice"
    if [[ ${#slices[@]} == 1 ]]; then
      thin="$executable"
    else
      lipo "$executable" -thin "$slice" -output "$thin"
    fi
    python3 inspect_signature.py slice "$thin" "$slice" "$platform_id"
  done | tee "$diag/slices.txt"
  python3 inspect_signature.py diagnostics "$diag"
  shasum -a 256 "$app/ProtectionLab"
  if [[ $sdk == iphoneos ]]; then
    python3 payload.py "$app" "$result/device.zip"
  fi
}
build_root=$(mktemp -d)
overall=0
sdks=(iphonesimulator iphoneos)
if [[ ${1:-} == --device-only ]]; then sdks=(iphoneos); fi
for sdk in "${sdks[@]}"; do
  set +e
  (set -euo pipefail; build_target "$sdk") >"$result/$sdk-inspection.log" 2>&1
  status=$?
  set -e
  cat "$result/$sdk-inspection.log"
  echo "$status" >"$result/$sdk-result.txt"
  if [[ $status != 0 ]]; then overall=1; fi
done
exit "$overall"

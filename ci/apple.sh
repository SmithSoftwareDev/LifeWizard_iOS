#!/bin/bash
set -euo pipefail
export LC_ALL=C
unset LIFEWIZARD_APPLE_CROSS_COMPILE
kind=${1:?Choose mac, sim, ui, protection or export}
case "$kind" in mac|sim|ui|protection|export) ;; *) exit 2 ;; esac
checkout=$(git rev-parse --show-toplevel)
cd "$checkout"
[[ "$(git rev-parse HEAD)" = "${GITHUB_SHA:?Expected checkout identity}" ]]
git diff --quiet HEAD --
python3 ci/verify-namespace.py
root=$(mktemp -d "${RUNNER_TEMP:?}/lw.XXXXXXXX")
root=$(cd "$root" && pwd -P)
ci="$checkout/ci"
if [[ "$kind" != export ]]; then
    umask 077
    # Keep native tools, paths and simulator identifiers off the public stream.
    # Only the validated report and fixed failure messages use descriptor 3.
    exec 3>&1 > "$root/native.log" 2>&1
    trap 'echo "Apple test setup failed before result collection" >&3' EXIT
fi
mkdir "$root/source"
git archive HEAD | tar -xf - -C "$root/source"
verify_inputs() { git -C "$checkout" diff --quiet HEAD -- && (cd "$checkout" && python3 "$ci/verify-inputs.py" "$root/source"); }
verify_inputs
cd "$root/source"
xcodebuild -version | tee "$root/xcode.txt"
grep -Fx 'Xcode 26.2' "$root/xcode.txt"
xcrun --sdk iphoneos --show-sdk-version | grep -Fx '26.2'
xcrun --sdk iphoneos metal --version
package_options=(-onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution
                 -clonedSourcePackagesDirPath "$root/SourcePackages")
unsigned=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=)
bundle_id=org.smithsoftware.lifewizard.iloader-test
ws=xtool/LifeWizard.xcworkspace

generate_wrapper() {
    local archive="$root/xtool.app.zip"
    curl --fail --location --proto '=https' --proto-redir '=https' --retry 2 \
        https://github.com/xtool-org/xtool/releases/download/1.22.2/xtool.app.zip -o "$archive"
    echo "88744b5d9ac79c78c51334d09819e39f677e7cdbcdaac9ba0f72b88eaaec4acf  $archive" | shasum -a 256 -c -
    ditto -x -k "$archive" "$root/tool"
    export PATH="$root/tool/xtool.app/Contents/Resources/bin:$PATH"
    xtool --version | grep -E '(^|[^0-9])1\.22\.2([^0-9]|$)'
    cp xtool.yml "$root/original.yml"
    printf 'version: 1\nbundleID: %s\niconPath: Sources/LifeWizard/Resources/AppIcon.png\n' "$bundle_id" > xtool.yml
    xtool dev generate-xcode-project
    cp "$root/original.yml" xtool.yml
    [[ -d "$ws" ]]
    local lockdir="$ws/xcshareddata/swiftpm"
    mkdir -p "$lockdir"
    if [[ -f "$lockdir/Package.resolved" ]]; then cmp Package.resolved "$lockdir/Package.resolved"; fi
    cp Package.resolved "$lockdir/Package.resolved"
    python3 "$ci/configure-native-app-icon.py" "$root"
    plutil -lint xtool/.xtool-tmp/LifeWizard/Info.plist
    verify_inputs
}

if [[ "$kind" == export ]]; then
    generate_wrapper
    xcodebuild -workspace "$ws" -scheme LifeWizard-App -configuration Release \
        "${package_options[@]}" -sdk iphoneos -destination 'generic/platform=iOS' \
        -derivedDataPath "$root/DeviceApp" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO LD_GENERATE_MAP_FILE=YES \
        "${unsigned[@]}" build > "$root/device-build.log" 2>&1
    verify_inputs
    cmp Package.resolved "$ws/xcshareddata/swiftpm/Package.resolved"
    bash "$ci/export.sh" "$root"
    verify_inputs
    mkdir "$RUNNER_TEMP/unsigned"
    cp "$root/LifeWizard-unsigned.ipa" "$root/IPA.sha256" "$RUNNER_TEMP/unsigned/"
    cp -R notices LICENSE THIRD-PARTY.md docs/kjv-bible-corpus.md Sources/LifeWizard/Resources/KJV1769-LICENSE.txt "$RUNNER_TEMP/unsigned/"
    printf '%s\n' "$GITHUB_SHA" > "$RUNNER_TEMP/unsigned/source-commit.txt"
    exit 0
fi

device=''
if [[ "$kind" == mac ]]; then
    destination=(-sdk macosx -destination platform=macOS)
else
    xcrun --sdk iphonesimulator --show-sdk-version | grep -Fx '26.2'
    device=$(xcrun simctl create LifeWizardCI com.apple.CoreSimulator.SimDeviceType.iPhone-16e com.apple.CoreSimulator.SimRuntime.iOS-26-2)
    [[ "$device" =~ ^[0-9a-fA-F-]{36}$ ]]
    if [[ "${GITHUB_ACTIONS:-}" = true ]]; then printf '::add-mask::%s\n' "$device"; fi
    xcrun simctl boot "$device"
    xcrun simctl bootstatus "$device" -b
    destination=(-sdk iphonesimulator -destination "platform=iOS Simulator,id=$device" -destination-timeout 90)
fi

if [[ "$kind" == ui ]]; then
    generate_wrapper
    python3 "$ci/ui/configure.py" xtool/.xtool-tmp/LifeWizard.xcodeproj
    # Match SwiftPM's single Debug slice. The package supplies the app's main.
    host=(-workspace "$ws" -scheme LifeWizardUITests -configuration Debug ONLY_ACTIVE_ARCH=YES)
else
    xcodebuild -list -json "${package_options[@]}" > "$root/schemes.json"
    scheme=$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
schemes = data.get("workspace", data.get("project", {})).get("schemes", [])
print(next(s for s in ("LifeWizard", "LifeWizard-Package") if s in schemes))
' "$root/schemes.json")
    host=(-scheme "$scheme")
fi
python3 "$ci/xcresult.py" "$kind" > "$root/selectors.txt"
tests=()
while IFS= read -r selector; do tests+=("$selector"); done < "$root/selectors.txt"
[[ ${#tests[@]} -gt 0 ]]
status=0
xcodebuild test "${host[@]}" "${package_options[@]}" "${destination[@]}" \
    -parallel-testing-enabled NO -derivedDataPath "$root/DerivedData" \
    -resultBundlePath "$root/run.xcresult" "${tests[@]}" "${unsigned[@]}" > "$root/apple-test.log" 2>&1 || status=$?
# Always collect evidence. No later error or successful extraction can mask
# xcodebuild's status. A successful build still needs every original gate.
inputs=0
verify_inputs || inputs=$?
diagnostics=0
trap - EXIT
python3 -B "$ci/apple_diagnostics.py" "$kind" "$root" "$device" "$status" "$inputs" >&3 || diagnostics=$?
if (( diagnostics != 0 )); then
    printf 'Apple qualification failed (xcodebuild=%d inputs=%d diagnostics=%d)\n' \
        "$status" "$inputs" "$diagnostics" >&3
fi
exit "$(( status != 0 ? status : (inputs != 0 ? inputs : diagnostics) ))"

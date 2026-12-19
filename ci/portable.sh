#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset LIFEWIZARD_APPLE_CROSS_COMPILE
work=${1:?Supply an absolute scratch directory}
[[ "$work" = /* ]]
mkdir -p "$work"
export XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data"
python3 ci/verify-namespace.py
swift --version
cp Package.resolved "$work/before.resolved"
swift build --build-tests --build-system native --disable-automatic-resolution \
  --skip-update --scratch-path "$work/build" --jobs 4
cmp "$work/before.resolved" Package.resolved
debug="$work/build/debug"
python3 ci/discover.py "$debug" "$(command -v swiftc)" "$work/discovery" | tee "$work/portable.log"
python3 ci/check-portable.py "$work/portable.log"
swiftc -parse-as-library -swift-version 6 -I "$debug/Modules" ci/randomized/ThreadScenarios.swift \
  "$debug"/LifeWizard.build/*.o "$debug"/LifeWizardTests.build/*.o -o "$work/randomized"
"$work/randomized" "${LW_SEED:-$(python3 -c 'import secrets; print(secrets.randbits(64))')}"

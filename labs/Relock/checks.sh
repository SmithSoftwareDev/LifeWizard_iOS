#!/bin/bash
set -euo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
work=$(mktemp -d)
swiftc -swift-version 6 -warnings-as-errors -parse-as-library ProtectionLab.swift ControlTests.swift -o "$work/controls"
"$work/controls" "$work"
EXAMPLE="$work/artificial.json" python3 -m unittest -v test_review test_inspect_signature

"""Fail before building if public identifiers drift. Never print discovered values."""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[1]
app = "org.smithsoftware.lifewizard"
test = app + ".iloader-test"


def require(condition):
    if not condition:
        sys.exit("Unexpected public application identity. Review the namespace locally.")


def check(path, pattern, wanted):
    file = root / path
    require(file.is_file() and not file.is_symlink())
    actual = re.findall(pattern, file.read_text(encoding="utf-8"), re.MULTILINE)
    require(sorted(actual) == sorted(wanted))


check("xtool.yml", r"^\s*bundleID:\s*(\S+)\s*$", [app])
check("Sources/LifeWizard/Services/LocalNotificationService.swift",
      r'static let (?:namespace|morningReviewIdentifier|morningScriptureIdentifierPrefix|eveningReviewIdentifier) = "([^"]+)"',
      [app + suffix for suffix in (".reminder", ".review.morning", ".review.morning.scripture.", ".review.evening")])
check("Sources/LifeWizard/Services/LocalMLXInferenceService.swift",
      r'Logger\(subsystem: "([^"]+)"', [app])
check("Tests/LifeWizardTests/LifeWizardTests.swift",
      r'"([A-Za-z0-9.-]+)\.reminder\.(?:00000000-|orphaned|synthetic)', [app] * 4)
for path in ("ci/apple.sh", "ci/export.sh"):
    check(path, r"^bundle_id=(\S+)$", [test])
check("ci/configure-native-app-icon.py", r'info\.get\("CFBundleIdentifier"\) == "([^"]+)"', [test])
check("ci/ui/configure.py", r'PRODUCT_BUNDLE_IDENTIFIER="([^"]+)"', [app + ".uitests"])
print("Public namespace checks passed.")

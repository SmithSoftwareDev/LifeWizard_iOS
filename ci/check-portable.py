"""Require all baseline identities and reconcile the complete XCTest summary."""
from collections import Counter
from pathlib import Path
import re
import sys

required = Path(__file__).with_name("portable-methods.txt").read_text().splitlines()
log = Path(sys.argv[1]).read_text()
passed = Counter(re.findall(r"^Test Case '([^']+)' passed ", log, re.M))
missing = set(required) - passed.keys()
if len(set(required)) != 573 or missing:
    sys.exit(f"Invalid portable baseline or missing methods: {sorted(missing)}")
if any(v != 1 for v in passed.values()) or re.search(r"^Test Case .+ (?:failed|skipped)", log, re.M):
    sys.exit("Duplicated, failed or skipped method")
if not re.search(r"Test Suite 'All tests' passed.*\n\s*Executed " + str(len(passed)) + r" tests, with 0 failures", log):
    sys.exit("Missing or inconsistent suite outcome")
print(f"{len(passed)} distinct methods passed, including all {len(required)} baseline methods.")

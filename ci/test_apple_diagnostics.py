"""Synthetic XCTest evidence only. These tests run without Apple tools."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import apple_diagnostics as diag
import xcresult


CI = Path(__file__).resolve().parent
DEST = "synthetic-destination"
PRIVATE = "DO_NOT_PUBLISH"
UI = xcresult.SUITES["ui"]
PROTECTION, = xcresult.SUITES["protection"]


def fixture(kind="ui"):
    target = "LifeWizardUITests" if kind == "ui" else "LifeWizardTests"
    device = {"platform": "macOS" if kind == "mac" else "iOS Simulator", "deviceId": DEST}
    config = {"configurationId": "synthetic"}
    count = len(xcresult.SUITES[kind])
    stats = dict(passedTests=count, failedTests=0, skippedTests=0, expectedFailures=0)
    summary = dict(result="Passed", testFailures=[], totalTestCount=count, **stats,
                   devicesAndConfigurations=[dict(device=device, testPlanConfiguration=config, **stats)])
    suites = {}
    for identifier in xcresult.SUITES[kind]:
        suite, name = identifier.split("/")
        suites.setdefault(suite, []).append(dict(
            name=name + "()", nodeIdentifier=identifier, nodeType="Test Case", result="Passed",
            nodeIdentifierURL=f"test://com.apple.xcode/TestPlan/{target}/{identifier}()"))
    bundle = dict(name=target, nodeType="UI test bundle" if kind == "ui" else "Unit test bundle",
                  children=[dict(name=k, nodeType="Test Suite", children=v) for k, v in suites.items()])
    tree = dict(devices=[device], testPlanConfigurations=[config],
                testNodes=[dict(nodeType="Test Plan", children=[bundle])])
    return summary, tree, next(iter(suites.values()))


class Diagnostics(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.bundle = self.root / "run.xcresult"
        self.bundle.mkdir()
        self.log = self.root / "apple-test.log"
        self.log.write_text("")
        tool = self.root / "xcrun"
        tool.write_text("""#!/bin/bash
set -eu
[[ $1 == xcresulttool && $2 == get ]]
case "$3" in
    test-results) name="$4" ;;
    log) name=console ;;
    build-results) name=build ;;
    *) exit 2 ;;
esac
fixture="${!#}/$name"
cat "$fixture"
if [[ -f "$fixture.fail" ]]; then echo DO_NOT_PUBLISH >&2; exit 70; fi
""")
        tool.chmod(0o700)
        environment = patch.dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"])
        environment.start()
        self.addCleanup(environment.stop)

    def write(self, summary, tree):
        (self.bundle / "summary").write_text(json.dumps(summary))
        (self.bundle / "tests").write_text(json.dumps(tree))

    def run_job(self, status, kind="ui", inputs=0, broken=False):
        # Exercise the actual bash status path, including xcodebuild redirection.
        tail = (CI / "apple.sh").read_text().split("\nstatus=0\nxcodebuild test ", 1)[1]
        shell = """set -euo pipefail
exec 3>&1 2>"$1/native.log"
root=$1; kind=$2; device=$3; ci=$4
host=(-scheme Test); package_options=(-test); destination=(-test); tests=(-test); unsigned=(-test)
rc=$5; integrity=$6
xcodebuild() { cat "$root/fixture.log"; return "$rc"; }
verify_inputs() { return "$integrity"; }
status=0
xcodebuild test """ + tail
        self.log.rename(self.root / "fixture.log")
        proc = subprocess.run(["bash", "-c", shell, "fixture", self.root, kind, DEST,
                               self.root if broken else CI, str(status), str(inputs)],
                              text=True, capture_output=True, timeout=30)
        self.assertNotIn(PRIVATE, proc.stdout + proc.stderr)
        self.assertNotIn(str(self.root), proc.stdout + proc.stderr)
        self.assertNotIn(DEST, proc.stdout + proc.stderr)
        if status:
            self.assertEqual(proc.returncode, status)
        return proc

    def test_success_for_each_exact_selection(self):
        for kind in xcresult.SUITES:
            summary, tree, _ = fixture(kind)
            xcresult.validate(kind, summary, tree, DEST)
            self.assertEqual(diag.cases(kind, summary, tree, DEST),
                             ("matched", dict.fromkeys(xcresult.SUITES[kind], "passed")))
        self.write(*fixture()[:2])
        proc = self.run_job(0)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertIn("ui passed 2 required methods", proc.stdout)

    def test_assertion_and_skipped_case_with_hostile_message(self):
        summary, tree, nodes = fixture()
        nodes[0].update(result="Failed", children=[dict(nodeType="Failure Message", name=PRIVATE)])
        nodes[1]["result"] = "Skipped"
        failure = f"/Users/{PRIVATE}/ConversationUITests.swift:25: error: XCTAssertTrue failed - More"
        summary.update(result="Failed", testFailures=[dict(failureText=failure)],
                       passedTests=0, failedTests=1, skippedTests=1)
        self.write(summary, tree)
        self.log.write_text(f'Wait for "More" Button\n{failure}\n::error::{PRIVATE}\n')
        result = self.run_job(65).stdout
        self.assertIn('"test-execution"', result)
        self.assertIn(f'"{UI[0]}", "failed"', result)
        self.assertIn(f'"{UI[1]}", "skipped"', result)
        self.assertIn('"ConversationUITests.swift", 25, "assert-true", "More"', result)
        self.assertNotIn("::", result)

    def test_nonzero_with_all_passing_leaves_cannot_qualify(self):
        self.write(*fixture()[:2])
        self.assertNotIn("ui passed 2", self.run_job(70).stdout)

    def test_compilation_failure_without_bundle(self):
        self.bundle.rmdir()
        self.log.write_text(f"/Users/{PRIVATE}/ConversationUITests.swift:25:8: error: cannot find {PRIVATE} in scope")
        output = self.run_job(65).stdout
        self.assertIn('"compilation"', output)
        self.assertIn('"missing", "missing"', output)
        self.assertIn('"ConversationUITests.swift", 25, "unresolved"', output)

    def test_truncated_results_do_not_prove_non_execution(self):
        summary, tree, nodes = fixture()
        nodes.pop()
        self.write(summary, tree)
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(f'"{UI[1]}", "unknown"', proc.stdout)
        summary.update(totalTestCount=1, passedTests=1)
        self.assertEqual(diag.cases("ui", summary, tree, DEST)[1][UI[1]], "unexecuted")

    def test_unexpected_method_never_appears_in_output(self):
        summary, tree, nodes = fixture()
        bad = json.loads(json.dumps(nodes[0]).replace(UI[0].split("/")[1], "test" + PRIVATE))
        nodes.append(bad)
        self.write(summary, tree)
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"unexpected"', proc.stdout)

    def test_duplicate_case_blocks_qualification(self):
        summary, tree, nodes = fixture()
        nodes.append(nodes[0])
        self.write(summary, tree)
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"duplicate"', proc.stdout)
        self.assertIn(f'"{UI[0]}", "conflict"', proc.stdout)

    def test_malformed_or_incomplete_documents(self):
        (self.bundle / "summary").write_text("{[")
        (self.bundle / "tests").write_text("{}")
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"malformed"', proc.stdout)
        self.assertNotIn('"passed"', proc.stdout)

    def test_inaccessible_bundle(self):
        self.bundle.rmdir()
        self.bundle.symlink_to(self.root)
        self.assertIn('"unreadable"', self.run_job(65).stdout)

    def test_extractor_nonzero_even_with_complete_json(self):
        self.write(*fixture()[:2])
        (self.bundle / "tests.fail").touch()
        self.log.write_text("Test Case '-[LifeWizardUITests.ConversationUITests "
                            "testDraftRelaunchSendAndTaskActions]' failed (0.1 seconds).\n")
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"tool-error"', proc.stdout)
        self.assertIn('"log-case"', proc.stdout)
        self.assertNotIn('"verified"', proc.stdout)

    def test_diagnostic_crash_keeps_native_status(self):
        proc = self.run_job(65, inputs=7, broken=True)
        self.assertIn('xcodebuild=65 inputs=7 diagnostics=', proc.stdout)

    def test_post_test_input_mismatch_cannot_pass(self):
        self.write(*fixture()[:2])
        self.assertEqual(self.run_job(0, inputs=6).returncode, 6)

    def test_wrong_destination_and_conflicting_identifiers(self):
        for what in ("destination", "identifier", "configuration", "bundle"):
            summary, tree, nodes = fixture()
            if what == "destination":
                tree["devices"][0]["deviceId"] = PRIVATE
            elif what == "identifier":
                nodes[0]["nodeIdentifierURL"] += PRIVATE
            elif what == "configuration":
                tree["testPlanConfigurations"] = [{"configurationId": PRIVATE}]
            else:
                tree["testNodes"][0]["children"][0]["name"] = PRIVATE
            with self.assertRaises(ValueError):
                xcresult.validate("ui", summary, tree, DEST)
            self.assertEqual(diag.cases("ui", summary, tree, DEST)[0], "conflict")

    def test_protection_observation_and_private_console(self):
        summary, tree, nodes = fixture("protection")
        nodes[0]["result"] = "Failed"
        summary.update(result="Failed", passedTests=0, failedTests=1, testFailures=[{}])
        self.write(summary, tree)
        label = "label=explicit-no-protection-atomic-replace basename=explicit-none.bin"
        (self.bundle / "console").write_text(
            f'LW_PROTECTION_ASSERT {label} actual=Optional(URLFileProtection(rawValue: '
            '"NSFileProtectionCompleteUntilFirstUserAuthentication")) expected=NSFileProtectionNone\n'
            f'LW_PROTECTION_OBSERVATION {label} fileManager={{ok raw=NSFileProtectionNone inode={PRIVATE}}} '
            f'url={{ok value=nil}}\nLW_PROTECTION_BYTES {label} count=5 equal=true\n'
            f'LW_PROTECTION_SETTER basename=setter-control.bin outcome=error domain={PRIVATE}\n'
            f'LW_PROTECTION_ASSERT label={PRIVATE} basename=x actual={PRIVATE} expected=unknown\n')
        result = self.run_job(65, "protection").stdout
        self.assertIn('"assert", "class-C", "none"', result)
        self.assertIn('"attributes", "none"', result)
        self.assertIn('"url", "nil"', result)
        self.assertIn('"equal"', result)
        self.assertIn('"setter", "error"', result)
        self.assertIn(f'"{PROTECTION}", "failed"', result)

    def test_validator_rejects_unapproved_values_even_inside_valid_report(self):
        for row in [("issue", PRIVATE, 0, "assertion", "-"), ("issue", "unknown", 42, "other", "-"),
                    ("ui-step", "tap", "More\n::error::"), ("case", UI[0], PRIVATE),
                    ("setter", "returned", PRIVATE), ("protection", PRIVATE, "url", "nil", "-")]:
            with self.assertRaises(ValueError):
                diag.render("ui", [("case", UI[0], "passed"), row], {})

    def test_cancelled_build_and_no_result_show_unexecuted(self):
        self.bundle.rmdir()
        self.log.write_text("Testing cancelled because the build failed.\n")
        proc = self.run_job(65)
        self.assertEqual(proc.stdout.count('"unexecuted"'), 2)

    def test_zero_xcode_status_does_not_override_failures(self):
        summary, tree, nodes = fixture()
        nodes[0].update(result="Failed", children=[{"name": PRIVATE}])
        self.write(summary, tree)
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"result-validation"', proc.stdout)

    def test_duplicate_json_key_and_partial_output(self):
        self.write(*fixture()[:2])
        path = self.bundle / "summary"
        path.write_text('{"result":"Failed",' + path.read_text()[1:])
        proc = self.run_job(0)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('"malformed"', proc.stdout)

    def test_failure_source_in_xcode_document_url(self):
        summary, tree, _ = fixture()
        summary["testFailures"] = [{"url": f"file:///Users/{PRIVATE}/ConversationUITests.swift"
                                          "#EndingColumnNumber=1&EndingLineNumber=42"}]
        self.write(summary, tree)
        self.log.write_text("ConversationUITests.swift:10:1: warning: noisy\n" * 100)
        self.assertIn('"ConversationUITests.swift", 42', self.run_job(65).stdout)

    def test_distinct_foundation_url_and_attribute_names(self):
        label = "label=explicit-no-protection-atomic-replace basename=explicit-none.bin"
        for name, expected in diag.CLASSES.items():
            url = name.replace("NSFileProtection", "NSURLFileProtection")
            rows = list(diag.protection(f'LW_PROTECTION_ASSERT {label} actual=Optional(URLFileProtection('
                                        f'rawValue: "{url}")) expected=NSURLFileProtectionNone'))
            self.assertEqual(rows[0][-2:], (expected, "none"))

    def test_failed_link_has_a_target_but_no_private_symbols(self):
        self.log.write_text(
            f'Ld /Users/{PRIVATE}/good normal (in target \'LifeWizardUITests\' from project \'LifeWizard\')\n'
            'ld: Undefined symbols for architecture arm64:\n'
            f'  "_main", referenced from: {PRIVATE}\n'
            f'  "_{PRIVATE}", referenced from: {PRIVATE}\n'
            'clang: error: linker command failed with exit code 1\n'
            'Testing cancelled because the build failed.\nThe following build commands failed:\n'
            f'   Ld /Users/{PRIVATE}/bad normal (in target \'LifeWizard-App\' from project \'LifeWizard\')\n')
        self.write({"totalTestCount": 0}, {"testNodes": []})
        output = self.run_job(65).stdout
        self.assertIn('"command", "Ld", "LifeWizard-App"', output)
        self.assertNotIn('"command", "Ld", "LifeWizardUITests"', output)
        self.assertIn('"build", "undefined", "arm64"', output)
        self.assertIn('"build", "main-entry", "main"', output)
        self.assertEqual(output.count('"unexecuted"'), 2)

    def test_build_prefix_is_not_a_linker_error(self):
        self.log.write_text('build: error: cannot find a required input\n')
        self.assertNotIn('"link"', self.run_job(65).stdout)

    def test_bounded_output(self):
        self.log.write_text((f"/Users/{PRIVATE}/ConversationUITests.swift:25: error: bad\n"
                             f"{PRIVATE}@example.invalid\n") * 1000)
        result = self.run_job(65).stdout
        self.assertLess(len(result), 1024)


if __name__ == "__main__":
    unittest.main()

"""Report bounded public diagnostics from private runner files. Never print tool output."""
import json
from pathlib import Path
import re
import subprocess
import sys

import xcresult


# Only source basenames from the reviewed checkout, never arbitrary paths.
ROOT = Path(__file__).resolve().parents[1]
OUTCOMES = {"Passed": "passed", "Failed": "failed", "Skipped": "skipped",
            "Not Run": "unexecuted", "Not Executed": "unexecuted"}
ISSUES = {
    "assert-true": r"XCTAssertTrue",
    "assert-false": r"XCTAssertFalse",
    "assert-equal": r"XCTAssertEqual",
    "assertion": r"XCTAssert|XCTFail|assertion fail",
    "expectation-timeout": r"asynchronous wait failed|unfulfilled expectation",
    "snapshot": r"snapshot|matching elements",
    "not-hittable": r"not hittable|hit point|not interactable",
    "keyboard": r"keyboard|failed to type",
    "query": r"multiple matching|failed to get",
    "invalid-predicate": r"predicate.*(?:invalid|parse|exception)|invalid predicate",
    "no-element": r"no matching|no matches found|element not found",
    "ui-automation": r"UI testing failure|failed to (?:tap|swipe)|automation session",
    "crash": r"crashed|fatal error|signal [0-9]+|unexpected exit|unexpectedly exited",
    "runtime": r"runtime error|uncaught exception|exception raised|invalid argument",
    "install": r"failed to install|unable to install",
    "launch": r"failed to (?:launch|boot|start)|could not launch|unable to launch",
    "runner": r"test runner|failed to load|testhost|lost connection|early unexpected",
    "timeout": r"timed out|timeout",
    "signing": r"codesign|provisioning profile|code signing|signing certificate",
    "link": r"linker command|undefined symbols|\bld: ",
    "module": r"no such module|could not build module|missing required module",
    "dependency": r"unable to resolve|could not resolve|package resolution",
    "isolation": r"actor.isolated|sendable|concurrency",
    "type": r"cannot convert|does not conform|type.check|ambiguous use|no member",
    "unresolved": r"cannot find|use of unresolved",
    "space": r"no space left|out of space",
    "compiler": r"compile.*failed|build failed|failed to build",
}
# Build output may contain arbitrary paths, arguments and symbol names.
# Classify a failing command and known causes, never emit its text.
BUILD_SIGNALS = {
    "cancelled-before-tests": r"testing cancelled because the build failed|testing canceled because the build failed",
    "build-failed": r"\*\* (?:TEST )?BUILD FAILED|^The following build commands failed",
    "app-entry": r"entry point|main executable|entry symbol",
    "link-error": r"^ld: (?!warning)|linker command failed",
    "undefined": r"undefined symbols?|symbols? not found|undefined reference",
    "duplicate": r"duplicate symbols?|multiple definition",
    "referenced": r"referenced from|referenced by",
    "main-entry": r"""['"\s]_main['",\s]|^_main\b|entry point .*main""",
    "debug-entry": r"debug_main_executable_dylib_entry_point|__debug_main|__debug_blank_executor",
    "implicit-link": r"could not parse or use implicit|auto-linked",
    "object-format": r"malformed|not a mach-o|unknown file type|built for newer",
    "missing-search-path": r"search path .*not found",
    "permission": r"operation not permitted|permission denied",
    "invalid-flag": r"unknown (?:option|argument)|unrecognized command line|unsupported option",
    "missing-file": r"could not open|can't open|could not find or use|unable to find|cannot open",
    "unsupported": r"unsupported|invalid value",
    "build-cycle": r"cycle inside|cycle in dependencies",
    "nonzero-command": r"command failed with exit code",
    "no-architecture": r"no architecture|no architectures|does not contain architecture",
    "missing-framework": r"framework.*not found|could not find.*framework",
    "missing-library": r"library.*not found|could not find.*library",
    "disallowed-link": r"cannot link directly|not an allowed client",
    "incompatible-platform": r"building for .*but linking|incompatible architecture|different platform",
    "missing-input": r"input file cannot be found|no such file|file not found",
    "duplicate-output": r"multiple commands produce|duplicate output",
    "module-failed": r"failed to emit module|no such module|could not build module",
    "signing-required": r"requires a development team|requires a provisioning profile|code ?sign.*failed",
    "swift-compile": r"SwiftCompile.*failed|emit-module command failed|SwiftDriver.*failed",
    "product-missing": r"test host|no target|could not find.*product|missing.*executable",
    "storage": r"no space left|out of space",
    "compiler-error": r"\berror:|fatal error:|^Command .* failed",
}
BUILD_TERMS = (
    "LifeWizardUITests", "LifeWizard-App", "LifeWizardApp", "LifeWizard", "ConversationUITests",
    "XCTestSwiftSupport", "XCTest", "XCUIApplication", "XCTestCase", "Testing", "XCTAutomationSupport",
    "SwiftUI", "SwiftUICore", "Foundation", "FoundationModels", "SwiftData", "UIKit",
    "Cmlx", "MLX", "MLXLLM", "MLXLMCommon", "Tokenizers", "Metal", "MetalKit", "Accelerate",
    "swiftCompatibility", "swiftCore", "swift_Concurrency", "swift_FORCE_LOAD", "libc++",
    "libSystem", "SwiftSyntax", "AppIcon", "Assets.car", "Info.plist", "arm64", "x86_64",
    "debug.dylib", "debug_main_executable_dylib_entry_point", "main", "mh_execute_header",
    "swiftObservation", "swiftCompatibilityConcurrency",
    "CoreAudioTypes", "CoreFoundation", "XCTestCore", "XCTRunner", "XCTestSupport",
    "XCUIAutomation", "os_log", "CoreML", "MetalPerformanceShaders",
    "AppKit", "SwiftOnoneSupport", "swiftXPC", "CoreGraphics", "AudioToolbox", "SwiftTesting",
    "XCTestBundlePath", "iphonesimulator", "iphoneos", "xctest", "libswift", "AppIntents",
)
COMMANDS = ("Ld", "SwiftCompile", "SwiftDriver", "SwiftEmitModule", "CompileSwift", "CompileC",
            "CompileMetalFile", "MetalLink", "CompileAssetCatalogVariant", "Copy", "CodeSign",
            "ProcessInfoPlistFile", "Validate", "ExtractAppIntentsMetadata", "PhaseScriptExecution")
TARGETS = {"LifeWizard-App", "LifeWizardUITests", "LifeWizard", "Cmlx", "MLX", "mlx-swift_Cmlx"}


def build_signals(lines):
    # Only attribute commands listed by Xcode in the failed-command section.
    failed_commands = False
    rows = {}
    commands = {}
    for line in lines:
        if len(line) > 16384:
            continue
        if line.startswith("The following build commands failed"):
            failed_commands = True
        if failed_commands and line.partition(" ")[0] in COMMANDS:
            target = next((t for t in TARGETS if f"in target '{t}'" in line), "unknown")
            commands["command", line.partition(" ")[0], target] = None
        if re.search(r": (?:warning|note):", line) and not re.search(r"auto-linked|implicit file", line):
            continue
        for signal, pattern in BUILD_SIGNALS.items():
            if not re.search(pattern, line, re.I):
                continue
            terms = [term for term in BUILD_TERMS if term in line]
            # Match the entry point precisely, not paths or identifiers containing "main".
            if "main" in terms and not re.search(r'(?<!\w)_?main\b', line):
                terms.remove("main")
            for term in terms[:6] or ["-"]:
                rows["build", signal, term] = None
    # Prefer a specific diagnostic to repeated secondary warnings.
    low = {"implicit-link", "missing-file", "no-architecture", "compiler-error"}
    return [*list(commands)[:5], *sorted(rows, key=lambda row: row[1] in low)[:31]]


UI_LABELS = {"Conversation", "Task request", "Send request", "All Tasks", "Actions for Buy milk",
             "Open task conversation", "Current task details", "Buy milk", "Send", "Current task",
             "More", "Settings", "Submission Details", "Done"}
FIXTURES = {
    "protected-create", "protected-atomic-replace", "plain-default-observation",
    "explicit-no-protection-atomic-replace", "explicit-no-protection-atomic-create",
    "explicit-no-protection-direct-create", "explicit-no-protection-direct-replace",
    "setter-before", "setter-after",
}
CLASSES = {"NSFileProtectionCompleteUntilFirstUserAuthentication": "class-C",
           "NSFileProtectionCompleteUnlessOpen": "class-B", "NSFileProtectionComplete": "class-A",
           "NSFileProtectionNone": "none"}
EXTRACTION = {"ok", "missing", "unreadable", "tool-error", "malformed"}
IDENTITY = {"matched", "unavailable", "incomplete", "duplicate", "unexpected", "conflict"}
PHASES = {"verified", "inputs", "compilation", "test-execution", "result-validation",
          "execution-or-build-unresolved"}


def sources():
    names = subprocess.check_output(["git", "-C", str(ROOT), "ls-files", "-z", "*.swift"])
    return {Path(p).name: len((ROOT / p).read_bytes().splitlines())
            for p in names.decode().split("\0") if p}


def render(kind, rows, files):
    """Check the entire output against finite vocabularies before writing a byte."""
    levels = set(CLASSES.values()) | {"nil", "error", "unknown"}
    schema = {
        "gate": (set(xcresult.SUITES), range(256), range(256), EXTRACTION, EXTRACTION,
                 IDENTITY, PHASES),
        "case": (set(xcresult.SUITES[kind]), set(OUTCOMES.values()) | {"unknown", "conflict"}),
        "log-case": (set(xcresult.SUITES[kind]), {"passed", "failed", "skipped", "started"}),
        "command": (set(COMMANDS), TARGETS | {"unknown"}),
        "build": (set(BUILD_SIGNALS), set(BUILD_TERMS) | {"-"}),
        "issue": (set(files) | {"unknown"}, range(100000), set(ISSUES) | {"other"},
                  UI_LABELS | {"-"}),
        "ui-step": ({"tap", "wait", "find", "type", "swipe"}, UI_LABELS),
        "protection": (FIXTURES, {"assert", "url", "attributes"}, levels, levels | {"-"}),
        "bytes": (FIXTURES, {"equal", "different"}),
        "setter": ({"returned", "error"},),
    }
    lines = []
    for tag, *values in rows:
        fields = schema[tag]
        if len(fields) != len(values) or any(
            type(v) is not (int if isinstance(allowed, range) else str) or v not in allowed
            for v, allowed in zip(values, fields)
        ):
            raise ValueError("unsafe fields")
        if tag == "issue" and values[1] > files.get(values[0], 0):
            raise ValueError("invalid source line")
        lines.append("LW_APPLE " + json.dumps([tag, *values], ensure_ascii=True))
    report = "\n".join(lines)
    if len(lines) > 160 or len(report) > 24000 or not re.fullmatch(r'[\w \[\].,/"+\n-]+', report, re.ASCII):
        raise ValueError("unsafe report")
    return report


def unique_keys(pairs):
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError("duplicate JSON key")
    return data


def extract(root, name, *arguments):
    """Accept only complete tool output. Partial stdout from a failed tool is untrusted."""
    bundle = root / "run.xcresult"
    try:
        if bundle.is_symlink():
            return "unreadable", None
        if not bundle.exists():
            return "missing", None
        if not bundle.is_dir():
            return "unreadable", None
        path = root / (name + ".raw")
        with path.open("xb") as stream:
            result = subprocess.run(["xcrun", "xcresulttool", "get", *arguments, "--path", str(bundle)],
                                    stdout=stream, stderr=subprocess.DEVNULL, timeout=45)
        if result.returncode:
            return "tool-error", None
        if name == "console":
            return "ok", path
        if path.stat().st_size > 16 * 1024 * 1024:
            return "malformed", None
        data = json.loads(path.read_bytes(), object_pairs_hook=unique_keys)
        if not isinstance(data, dict):
            return "malformed", None
        return "ok", data
    except (ValueError, RecursionError):
        return "malformed", None
    except (OSError, subprocess.SubprocessError):
        return "unreadable", None


def cases(kind, summary, tree, destination):
    """Diagnostic outcomes only. The independent strict validator decides qualification."""
    outcomes = dict.fromkeys(xcresult.SUITES[kind], "unknown")
    if summary is None or tree is None:
        return "unavailable", outcomes
    seen = set()
    identity = "matched"

    def visit(node, parents=()):
        nonlocal identity
        if node["nodeType"] == "Test Case":
            method = xcresult.case_identity(kind, node, parents)
            if method not in outcomes:
                identity = "unexpected"
            elif method in seen:
                identity = "duplicate"
                outcomes[method] = "conflict"
            else:
                seen.add(method)
                outcomes[method] = OUTCOMES.get(node["result"], "unknown")
            return
        expected = ("Test Plan", "UI test bundle" if kind == "ui" else "Unit test bundle",
                    "Test Suite")
        if len(parents) >= len(expected) or node["nodeType"] != expected[len(parents)]:
            raise ValueError("unexpected group")
        for child in node.get("children", []):
            visit(child, parents + (node,))

    try:
        xcresult.check_destination(kind, summary, tree, destination)
        plan, = tree["testNodes"]
        visit(plan)
        if identity == "matched" and (len(seen) != len(outcomes) or "unknown" in outcomes.values()):
            identity = "incomplete"
            # A truncated or missing tree alone cannot prove non-execution.
            if (type(summary.get("totalTestCount")) is int and summary["totalTestCount"] == len(seen)
                    and sum(summary[k] for k in ("passedTests", "failedTests", "skippedTests")) == len(seen)):
                for method in outcomes.keys() - seen:
                    outcomes[method] = "unexecuted"
    except (LookupError, ValueError, TypeError, AttributeError):
        return "conflict", dict.fromkeys(outcomes, "unknown")
    return identity, outcomes


def protection(line):
    def level(text):
        if text.startswith("error"):
            return "error"
        # URLFileProtection and FileProtectionType use different raw constants.
        text = text.replace("NSURLFileProtection", "NSFileProtection")
        for pattern, value in CLASSES.items():
            if re.search(r"\b" + pattern + r"\b", text):
                return value
        return "nil" if re.search(r"\bnil\b", text) else "unknown"

    setter = re.search(r"LW_PROTECTION_SETTER basename=setter-control\.bin outcome=(returned|error)\b", line)
    if setter:
        yield "setter", setter[1]
    match = re.search(r"LW_PROTECTION_(ASSERT|OBSERVATION|BYTES) label=([a-z-]+) basename=\S+ (.*)", line)
    if not match or match[2] not in FIXTURES:
        return
    event, name, values = match.groups()
    if event == "ASSERT" and " expected=" in values:
        actual, expected = values.split(" expected=", 1)
        yield "protection", name, "assert", level(actual), level(expected)
    elif event == "OBSERVATION":
        for field, label in (("fileManager", "attributes"), ("url", "url")):
            value = re.search(field + r"=\{([^}]*)\}", values)
            if value:
                yield "protection", name, label, level(value[1]), "-"
    elif event == "BYTES":
        equal = re.search(r"\bequal=(true|false)\b", values)
        if equal:
            yield "bytes", name, "equal" if equal[1] == "true" else "different"


def strings(value):
    if isinstance(value, dict):
        for item in value.values():
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, str):
        yield from value.splitlines()


def log_lines(path):
    if path and path.is_file() and not path.is_symlink():
        with path.open(errors="replace") as stream:
            for line in stream:
                if len(line) <= 16384:
                    yield line.strip()
                elif "LW_PROTECTION_" in line and len(line) < 2_000_000:
                    yield from line.split(r"\n")


def log_case(kind, line):
    # Independently report runner events even if no usable result bundle
    # survived. These hints never satisfy the XCTest identity checks.
    match = re.search(r"Test [Cc]ase '([^']{1,300})' (passed|failed|skipped|started)\b", line)
    if not match:
        return None
    for name in xcresult.SUITES[kind]:
        suite, method = name.split("/")
        target = "LifeWizardUITests" if kind == "ui" else "LifeWizardTests"
        if match[1] in (f"{suite}.{method}", f"{suite}.{method}()",
                        f"-[{suite} {method}]", f"-[{target}.{suite} {method}]"):
            return "log-case", name, match[2]
    return None


def collect(kind, root, files, reports, console):
    issues, observations, actions = {}, {}, []
    events = {}
    compile_failure = False
    cancelled_build = False

    def lines():
        yield from log_lines(root / "apple-test.log")
        for report in reports:
            yield from strings(report)
        yield from log_lines(console)

    for line in lines():
        if len(line) > 16384:
            continue
        if kind in ("ui", "protection"):
            event = log_case(kind, line)
            if event:
                events[event] = None
        if kind == "protection" and "LW_PROTECTION_" in line:
            for observation in protection(line):
                observations[observation] = None
        label = "-"
        if kind == "ui":
            label = next((s for s in sorted(UI_LABELS, key=len, reverse=True)
                          if s in line and (f'"{s}"' in line or line.endswith(" - " + s))), "-")
            step = re.search(r"\b(Tap|Wait|Find|Type|Swipe)\b", line)
            if step and label != "-":
                actions.append(("ui-step", step[1].lower(), label))
        if re.search(r": (?:warning|note):", line):
            continue
        match = re.search(r"(?<![\w-])([\w-]+\.swift)(?::|#[^#\s]{0,200}?(?:Starting|Ending)LineNumber=|\()(\d{1,5})\b", line)
        file, number = "unknown", 0
        if match and match[1] in files and 0 < int(match[2]) <= files[match[1]]:
            file, number = match[1], int(match[2])
        if re.search(r"Testing cancel(?:l)?ed because the build failed", line, re.I):
            cancelled_build = True
        if re.search(r"\*\* (?:TEST )?BUILD FAILED|build failed|compilation failed|"
                     r"SwiftCompile.*failed|\.swift:\d+:\d+: (?:fatal )?error:|^ld: |^clang: error:", line, re.I):
            compile_failure = True
        if not (re.search(r"\berror:|failed|failure|XCTAssert|unfulfilled|crashed|timed out", line, re.I)
                or (match and file in ("P0FileProtectionObservationTests.swift", "ConversationUITests.swift"))):
            continue
        code = next((tag for tag, pattern in ISSUES.items() if re.search(pattern, line, re.I)), "other")
        if (number or code != "other" or "error:" in line) and len(issues) < 20:
            issues["issue", file, number, code, label] = None
    build = build_signals(lines()) if compile_failure else []
    return compile_failure, cancelled_build, [*build, *events, *issues, *list(observations)[:40], *actions[-8:]]


def diagnose(kind, root, device, status, inputs):
    a, summary = extract(root, "summary", "test-results", "summary")
    b, tree = extract(root, "tests", "test-results", "tests")
    identity, outcomes = cases(kind, summary, tree, device)
    ok = False
    if not status and not inputs and a == b == "ok":
        try:
            xcresult.validate(kind, summary, tree, device)
            ok = True
        except (LookupError, TypeError, ValueError, AttributeError):
            pass
    reports = [summary, tree]
    console = None
    if not ok:
        reports.append(extract(root, "build", "build-results")[1])
        if kind in ("ui", "protection"):
            for index, method in enumerate(outcomes):
                reports.append(extract(root, f"details-{index}", "test-results", "test-details",
                                       "--test-id", method)[1])
                if kind == "ui":
                    reports.append(extract(root, f"steps-{index}", "test-results", "activities",
                                           "--test-id", method)[1])
    if kind == "protection":
        _, console = extract(root, "console", "log", "--type", "console")
    files = sources()
    compiler, cancelled_build, diagnostics = collect(kind, root, files, reports, console)
    if ok:
        phase = "verified"
    elif inputs:
        phase = "inputs"
    elif not status:
        phase = "result-validation"
    elif "failed" in outcomes.values() or any(r[0] == "log-case" and r[2] == "failed" for r in diagnostics):
        phase = "test-execution"
    elif compiler:
        phase = "compilation"
        no_launch = cancelled_build or any(row[0] == "command" for row in diagnostics)
        if (no_launch and not any(row[0] == "log-case" for row in diagnostics)
                and not (summary or {}).get("totalTestCount")
                and all(result == "unknown" for result in outcomes.values())):
            outcomes = dict.fromkeys(outcomes, "unexecuted")
    else:
        phase = "execution-or-build-unresolved"
    rows = [("gate", kind, status, inputs, a, b, identity, phase)]
    rows.extend(("case", name, result) for name, result in outcomes.items())
    return ok, render(kind, [*rows, *diagnostics], files)


if __name__ == "__main__":
    try:
        k, folder, destination, rc, integrity = sys.argv[1:]
        accepted, output = diagnose(k, Path(folder), destination, int(rc), int(integrity))
    except Exception:
        print("LW_APPLE report unavailable or rejected")
        sys.exit(1)
    print(output)
    if not accepted:
        sys.exit(1)
    print(f"{k} passed {len(xcresult.SUITES[k])} required methods on the expected destination")

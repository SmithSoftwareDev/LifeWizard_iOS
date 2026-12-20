"""Temporary read-only check of the single fresh simulator from this UI job."""
import json
from pathlib import Path
import subprocess
import sys
import uuid

root, = Path(sys.argv[1]).glob("lw.*/run.xcresult")
run = root.parent


def capture(*args):
    result = subprocess.run(["xcrun", *args], timeout=40, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, check=True)
    return result.stdout.decode("utf-8", errors="replace")


def read(path):
    if not path.is_file() or path.is_symlink() or path.stat().st_size > 65536:
        raise ValueError()
    return json.loads(path.read_bytes())



def classify(layer):
    # Fixed vocabulary only. Never print a message, symbol, file path, URL or device ID.
    types = {"Runtime Warning": "runtime", "Skip Message": "skip", "Source Code Reference": "source",
             "Test Plan Configuration": "configuration", "Expected Failure": "expected",
             "Test Value": "value", "Expression": "expression"}
    phrases = {
        "invalidDimension": "Invalid frame dimension (negative or non-finite).",
        "stateUpdate": "Modifying state during view update, this will cause undefined behavior.",
        "publishing": "Publishing changes from within view updates is not allowed, this will cause undefined behavior.",
        "sheet": "Currently, only presenting a single sheet is supported.",
        "picker": "the selection is invalid", "gesture": "gesture gate timed out",
        "constraint": "Unable to simultaneously satisfy constraints", "layout": "layout",
        "focus": "focus", "viewUpdate": "view update", "presentation": "present",
        "autolayout": "constraint", "frame": "frame", "negative": "negative", "finite": "finite",
        "invalid": "invalid", "hang": "hang", "timeout": "timeout", "timedOut": "timed out",
        "slow": "slow", "unresponsive": "unresponsive", "undefined": "undefined behavior",
        "multiple": "multiple times", "duplicate": "duplicate", "onChange": "onChange",
        "preference": "preference", "history": "HistoryBottom", "scroll": "scroll",
        "navigation": "navigation", "sheetPresentation": "sheet", "toolbar": "toolbar",
        "dismiss": "dismiss", "binding": "binding", "pickerType": "Picker",
        "environment": "environment", "state": "state", "attributeGraph": "AttributeGraph",
        "cycle": "cycle", "contextMenu": "contextmenu", "menu": "menu", "window": "window",
        "textField": "textfield", "textInput": "textinput", "keyboard": "keyboard",
        "background": "background", "priority": "priority inversion", "checker": "checker",
        "thread": "thread", "main": "main thread", "swiftData": "SwiftData", "coreData": "CoreData",
        "swiftUI": "SwiftUI", "uiKit": "UIKit", "swift": "Swift", "foundation": "Foundation",
        "dataRace": "data race", "actor": "actor", "accessibility": "accessibility",
        "taskView": "TaskConversationView", "conversation": "ConversationView", "content": "ContentView",
        "view": "view", "fileIO": "File I/O", "synchronous": "synchronous",
        "animation": "animation", "position": "position", "geo": "geometry",
        "unsafe": "unsafe", "launch": "launch", "record": "record",
        "render": "render", "uiTest": "UI testing", "performance": "performance",
        "app": "LifeWizard", "network": "network", "simulator": "Simulator",
        "test": "test", "system": "system", "type": "type", "issue": "issue",
    }
    for test in layer:
        label = {"testDraftRelaunchSendAndTaskActions":"task", "testSettingsSubmissionDetailsAndReturn":"settings"}.get(
            test.get("name", "").removesuffix("()"), "unknown")
        children = test.get("children", [])
        count = ["none", "single", "two", "three", "four", "five", "many"][min(len(children), 6)]
        print("THREAD", label + "_" + count, True)
        matches = set()
        for child in children[:24]:
            kind = types.get(child["nodeType"], "other")
            matches.add("type_" + kind)
            message = child.get("name", "")
            for key, phrase in phrases.items():
                if message.strip() == phrase:
                    matches.add("exact_" + key)
                if phrase.casefold() in message.casefold():
                    matches.add("topic_" + key)
        for signal in sorted(matches):
            print("THREAD", label + "_" + signal, True)


def describe():
    # No names, values, URLs, file contents or identifiers leave this step.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import xcresult
    summary = json.loads((run / "summary.raw").read_bytes())
    tree = json.loads((run / "tests.raw").read_bytes())
    entry, = summary["devicesAndConfigurations"]
    print("THREAD summaryPassed", summary.get("result") == "Passed")
    print("THREAD emptyFailures", summary.get("testFailures") == [])
    print("THREAD totalTwo", summary.get("totalTestCount") == 2)
    for label, obj in (("summary", summary), ("destination", entry)):
        for key in ("passedTests", "failedTests", "expectedFailures", "skippedTests"):
            expected = 2 if key == "passedTests" else 0
            print("THREAD", label + "_" + key, type(obj.get(key)) is int and obj[key] == expected)
            if key not in obj:
                print("THREAD", label + "_" + key + "_absent", True)
    try:
        # Reproduce the parser decision locally. Original validation independently
        # checked the destination against the simulator created by ci/apple.sh.
        xcresult.validate("ui", summary, tree, tree["devices"][0]["deviceId"])
        print("THREAD strict", True)
    except (LookupError, TypeError, ValueError, AttributeError) as error:
        category = {"Case did not pass exactly once": "leaf", "Failed test group or case": "group",
                    "Incomplete or failed test run": "summary", "Missing, unexpected or duplicate methods": "set",
                    "Unexpected XCTest hierarchy": "structure",
                    **{"Unexpected " + k: k for k in ("passedTests", "failedTests", "skippedTests", "expectedFailures")}}
        print("THREAD validation_" + category.get(str(error), "unknown"), True)
    layer = tree["testNodes"]
    for level in ("plan", "bundle", "suite", "case"):
        print("THREAD", level + "_passed", all(n.get("result") in (None, "Passed") for n in layer))
        if level == "case":
            classify(layer)
            print("THREAD twoLeaves", len(layer) == 2)
            print("THREAD allLeaves", all(not n.get("children") for n in layer))
            print("THREAD bothSingle", all(len(n.get("children", [])) == 1 for n in layer))
        layer = [child for n in layer for child in n.get("children", [])]
    seen = set()
    for node in layer[:16]:
        kinds = ("Test Case", "Test Case Run", "Repetition", "Test Repetition", "Test Case Repetition",
                 "Test Case Iteration", "Iteration", "Test Case Attempt", "Retry", "Run", "Test Run",
                 "Device", "Configuration", "Test Configuration", "Test Suite", "Test Plan", "Test Target",
                 "Performance Metric", "Performance Measurement", "Performance Metrics",
                 "Arguments", "Test Argument", "Attachment", "Screenshot", "Video", "Screen Recording",
                 "Activity", "Action", "Test Activity", "Test Case Attachment", "Metadata", "Message",
                 "Failure Message", "Expected Failure", "Issue", "Test Issue", "Warning", "Warning Message",
                 "Test Case Warning", "Test Case Issue", "System Failure", "System Issue")
        kind = next((k.replace(" ", "_") for k in kinds if node.get("nodeType") == k), "other")
        seen.add("child_" + kind)
        for key in ("duration", "durationInSeconds", "children", "nodeIdentifier", "nodeIdentifierURL",
                    "name", "nodeType", "result", "details", "tags", "arguments", "testIdentifier"):
            if key in node:
                seen.add("key_" + key)
        if node.get("children"):
            seen.add("nonemptyChildren")
        if node.get("result") == "Passed":
            seen.add("childPassed")
        if node.get("result") == "Failed":
            seen.add("childFailed")
        for name in ("Screen Recording", "Screenshot", "Run", "Run 1", "Repetition 1", "Iteration 1"):
            if node.get("name") == name:
                seen.add("known_" + name.replace(" ", "_").rstrip("1"))
    for name in sorted(seen):
        print("THREAD", name, True)



def details(run, flags):
    # Treat all diagnostic bytes as private. Emit only bounded category matches.
    import re
    tests = json.loads((run / "tests.raw").read_bytes())
    ident = str(uuid.UUID(tests["devices"][0]["deviceId"])).upper()
    keys = {word: word for word in """
AppShellView ContentView ConversationView CoreData SettingsView TCC TaskConversationView UIKitCore
URL UTType XCTest access accessibility accessory after alert alloc animating animation annotation
application assert attempt attribute attributeGraph autolayout available background before begin
being binding blocking bounds bridge bug bundle button cache called camera cell change collection
configuration conflict conform constraint container context contextMenu coordinate critical cycle
data deadlock decode delay detected direction disk dismiss dispatch display distance draft duplicate
duration empty entity environment error fallback file focus format framework function geometry
gesture graph hierarchy icon identifier image initial input interact interaction internal invalid
issue item journal keyboard keychain latency launch list load mainActor matching memory message
missing model modifier modifying multiple must mutable navigation navigationStack network observer
open orientation overflow override perform picker policy position posix preference present
presentationController primary priority processing progress prompt push qos queue queued read reason
reentrant request requires responder rotat running runtime safety scene scenePhase screen scroll
seconds selection send service session should size stack stale state string suspend swiftData
swiftui symbol synchronous system table text thread timeout timing transaction transition type
unable unavailable unbalanced unexpected unimplemented unrecognized unresponsive unsafe update value
view visual voice window write zero
""".split()}
    keys.update({
        "updatedFrequently": "multiple times per frame", "padding": "padding",
        "height": "height", "width": "width", "dimension": "frame dimension", "sample": "sample",
        "frame": "frame", "minMax": "contradictory frame", "boundPref": "bound preference",
        "onChange": "onchange", "device": "device", "cannot": "cannot", "task": "task",
        "extension": "extension", "download": "download", "semaphore": "semaphore",
        "ThreadPerformance": "thread performance checker", "static": "static",
        "mainThreadCheck": "main thread checker", "publication": "publishing changes",
        "overlay": "overlay", "uiapi": "ui api", "unavailableModel": "language model",
        "HistoryBottom": "historybottom", "history": "history", "proxy": "proxy",
        "report": "report", "fault": "fault", "nil": "nil", "nan": "nan",
        'multiWarning': 'multiple runtime warnings',
        'dimension': 'invalid frame dimension (negative or non-finite)', 'unsupported': 'not supported',
        'deprecate': 'deprecated', 'mutation': 'mutat', 'observed': 'observ', 'nonSendable': 'sendable',
        'complete': 'completion', 'notFound': 'not found', 'failed': 'fail', 'use': 'using',
        'objc': 'objective-c', 'set': 'setting', 'tab': 'tabbar', 'notInstalled': 'not installed',
        'nonMain': 'non-main', 'hang': 'hang detected', 'visibility': 'visible',
        'systemImage': 'system image', 'each': 'foreach',
        'preferenceUpdate': 'tried to update multiple times per frame', 'inconsistency': 'inconsisten',
        'log': 'logging', 'plist': 'info.plist', 'deprecated': 'deprecat',
        'constraintConflict': 'unable to simultaneously satisfy constraints', 'syncCall': 'synchronously',
        'io': 'i/o', 'appGroup': 'app group', 'localization': 'localiz', 'blockingWait': 'waiting',
        'animationSample': 'invalid sample', 'buttonPress': 'pressed', 'timedOut': 'timed out',
        'graphCycle': 'cycle detected', 'chrome': 'bar', 'safeArea': 'safe area', 'hit': 'hittable',
    })
    # Times and raw OS strings stay inside this job. Report only test steps.
    from datetime import datetime
    phases = set("launch mainFocus enterTitle terminate relaunch refocus submit beginList menu openSheet taskFocus enterQuestion sendAnswer waitAnswer details finished settings".split())
    timeline = set()
    def checkpoints(text):
        for label, stamp in re.findall(r"LW_SEGMENT_([a-zA-Z]+)_([0-9]{10}\.[0-9]+)_END", text):
            if label in phases:
                timeline.add((float(stamp), label))
    checkpoints((run / "apple-test.log").read_text(errors="replace"))
    def timing(stamp, source):
        try:
            when = datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
            prior = [t for t in sorted(timeline) if 0 <= when - t[0] <= 30]
            if prior:
                flags.add("stage_" + source + "_" + prior[-1][1])
            else:
                flags.add("stage_unknown")
        except Exception:
            flags.add("stage_unavailable")
    def identify(msg, group):
        warning = ("Adding '_UIReparentingView' as a subview of UIHostingController.view is not supported "
                   "and may result in a broken view hierarchy. Add your view above UIHostingController.view "
                   "in a common superview or insert it into your SwiftUI content in a UIViewRepresentable instead.")
        if warning in msg:
            flags.add("confirmed_" + group + "_exactReparenting")
        if "as a subview of UIHostingController.view is not supported" not in msg:
            return
        flags.add("confirmed_" + group + "_unsupportedHostingSubview")
        for term in ("_UIReparentingView", "UIHostingController", "UIHostingView", "UIViewRepresentable",
                     "UITextField", "UITextView", "UIInput", "Keyboard", "Accessory", "Selection",
                     "UINavigation", "UILayout", "Menu", "Toolbar", "Presentation", "Dimming",
                     "Gesture", "ScrollView", "Container", "Transition", "Context", "Snapshot",
                     "Animation", "UIText", "UIButton", "BarButton", "TextEffects", "Preview",
                     "Backdrop", "Overlay", "Graphics", "Focus", "Wrapper", "Shadow", "Bar",
                     "List", "HostingScrollView", "Effect", "Popover", "Glass", "Background"):
            if term in msg:
                flags.add("confirmed_" + group + "_" + term)
    def categorize(stack):
        for term in ("keyboard", "textinput", "textfield", "textview", "selection", "response", "focus",
                     "contextmenu", "tableview", "accessory", "reparent", "hosting", "toolbar", "swiftui",
                     "uikit", "sheet", "present", "dismiss", "popover", "menu", "button", "screen",
                     "taskconversationview", "conversationview", "navigation", "layout", "list", "render",
                     "addsubview", "window", "transition", "animate", "overlay", "responder", "edit"):
            if term in stack:
                flags.add("frame_" + term)
    def mark(scope, text):
        identify(text, scope)
        flags.add(scope + "_observed")
        for key, phrase in keys.items():
            if phrase.casefold() in text.casefold():
                flags.add(scope + "_" + key)
    def walker(item):
        if isinstance(item, dict):
            if item.get("nodeType") == "Runtime Warning":
                mark("reason", item.get("name", ""))
            for k, v in item.items():
                if "warning" in k.lower() and isinstance(v, (dict, list)) and v:
                    mark("detail", str(v)[:4096])
                walker(v)
        elif isinstance(item, list):
            for v in item:
                walker(v)
    walker(tests)
    # Optional xcresulttool lookups can leave empty files. Keep other sources independent.
    for i, name in enumerate(["details-0.raw", "steps-0.raw", "summary.raw"]):
        try:
            walker(json.loads((run / name).read_bytes()))
        except Exception:
            flags.add(("missingDetails", "missingActivity", "missingSummary")[i])
    nodes = tests["testNodes"]
    for level in range(3):
        nodes = [v for n in nodes for v in n.get("children", [])]
    test = next(t for t in nodes if t.get("name", "").startswith("testDraftRelaunch"))
    indicators = (r"runtime.warning|runtime-issue|warnings?[: ]|invalid.frame|invalid.sample|simultaneously satisfy|would cause|"
                  r"multiple times per frame|undefined behavior|should not be called|priority inversion|data race|"
                  r"non-finite|cycle.detected|attempt.to.present|accessing.state|main thread checker|runtime issue")
    def scan(item, group):
        if isinstance(item, str):
            identify(item, group)
            checkpoints(item)
            if len(item) < 4096 and re.search(indicators, item, re.I):
                mark(group, item)
        elif isinstance(item, dict):
            for k, val in item.items():
                if "stack" in k.lower() or "frame" in k.lower():
                    categorize(str(val)[:32000].lower())
                if "runtime" in k.lower() and isinstance(val, (dict, list)) and val:
                    mark(group, str(val)[:4096])
                if k in ("title", "activityType", "type", "issueType", "nodeType") and "runtime" in str(val).lower():
                    mark(group, str(item)[:1024])
                scan(val, group)
        elif isinstance(item, list):
            for v in item:
                scan(v, group)
    for op, group in (("test-details", "testDetail"), ("activities", "activity")):
        for lookup in ("nodeIdentifierURL", "nodeIdentifier"):
            try:
                resp = json.loads(capture("xcresulttool", "get", "test-results", op, "--test-id",
                                          test[lookup], "--path", root))
                flags.add(group + "_checked")
                walker(resp)
                scan(resp, group)
                break
            except Exception:
                continue
    def get_legacy(ref=None):
        args = ["xcresulttool", "get", "object", "--legacy", "--path", root, "--format", "json"]
        if ref:
            args.extend(["--id", ref["id"]["_value"]])
        return json.loads(capture(*args))
    def test_refs(value):
        if isinstance(value, list):
            for entry in value:
                yield from test_refs(entry)
        if isinstance(value, dict):
            if "summaryRef" in value:
                yield value["summaryRef"]
            for v in value.values():
                yield from test_refs(v)
    try:
        legacy = get_legacy()
        for item in legacy["actions"]["_values"][:1]:
            result = item["actionResult"]
            flags.add("legacyChecked")
            for entry in result.get("issues", {}).get("warningSummaries", {}).get("_values", [])[:32]:
                mark("legacy", entry.get("message", {}).get("_value", ""))
            for key, category in (("testsRef", "testRef"), ("logRef", "actionRef")):
                try:
                    record = get_legacy(result[key])
                    flags.add(category + "_checked")
                    scan(record, category)
                    for ref in list(test_refs(record))[:2]:
                        scan(get_legacy(ref), "testSummary")
                        flags.add("testSummary_checked")
                except Exception:
                    flags.add(category + "_unavailable")
    except Exception:
        flags.add("legacyUnavailable")
    try:
        console = capture("xcresulttool", "get", "log", "--type", "console", "--path", root)
        pattern = r"runtime warning|runtime.issues|runtime issue|invalid frame|invalid sample|constraint|checker|priority inversion|should not be called|SwiftUI.*warning|undefined behavior|multiple times per frame|invalid update"
        for line in console.splitlines():
            if re.search(pattern, line, re.I):
                mark("console", line[:2048])
    except Exception:
        flags.add("consoleUnavailable")
    if len(timeline) >= 16:
        flags.add("stage_timelinePresent")
    try:
        pred = 'process == "LifeWizard-App" AND (subsystem == "com.apple.runtime-issues" OR messageType == "Fault" OR messageType == "Error")'
        lines = capture("simctl", "spawn", ident, "log", "show", "--last", "6m", "--style", "ndjson", "--predicate", pred)
        flags.add("simlogChecked")
        for line in lines.splitlines():
            if not line.startswith("{"):
                continue
            item = json.loads(line)
            if item.get("subsystem") != "com.apple.runtime-issues":
                scan(item.get("eventMessage"), "related")
                continue
            timing(item.get("timestamp", ""), "os")
            mark("os", item.get("eventMessage", ""))
            identify(item.get("formatString", ""), "format")
            for lib in ("SwiftUI", "SwiftUICore", "UIKitCore", "CoreData", "SwiftData", "Foundation", "libswiftCore", "CoreFoundation", "LifeWizard-App", "AttributeGraph"):
                if lib in item.get("senderImagePath", ""):
                    flags.add("sender_" + lib.replace("-", "_"))
    except Exception:
        flags.add("simlogUnavailable")


warnings = set()
try:
    details(run, warnings)
except Exception:
    warnings.add("warningDetailsUnavailable")
for token in sorted(warnings, key=lambda k: (not k.startswith(("stage_", "confirmed_", "os_", "sender_", "frame_", "simlog")), k))[:150]:
    print("THREAD", token, True)


try:
    describe()
except Exception:
    print("THREAD descriptionUnavailable", True)


def inspect():
    device, = json.loads((run / "tests.raw").read_bytes())["devices"]
    ident = str(uuid.UUID(device["deviceId"])).upper()
    if device["platform"] != "iOS Simulator":
        raise ValueError()
    devices = json.loads(capture("simctl", "list", "devices", "booted", "-j"))["devices"]
    sim, = [d for d in devices["com.apple.CoreSimulator.SimRuntime.iOS-26-2"]
            if d["udid"].upper() == ident and d["name"] == "LifeWizardCI" and d["state"] == "Booted"]
    data = Path(capture("simctl", "get_app_container", ident,
                        "org.smithsoftware.lifewizard.iloader-test", "data").strip()).resolve(strict=True)
    if ident not in data.parts or data.parts[-4:-1] != ("Containers", "Data", "Application"):
        raise ValueError()
    folder = data / "Library/Application Support"
    if folder.resolve(strict=True) != folder:
        raise ValueError()
    name = "LifeWizardTaskConversations.json"
    thread, = read(folder / name)["threads"]
    task = str(uuid.UUID(thread["taskID"])).upper()
    if thread["taskTitleAtLastUpdate"] != "Buy milk":
        raise ValueError()
    prompt = "When did I finish it?"
    messages = thread["messages"]
    print("THREAD pair", len(messages) == 2)
    print("THREAD question", any(m["role"] == "user" and m["content"] == prompt for m in messages))
    print("THREAD answer", any(m["role"] == "assistant" and m.get("origin") == "ledger"
                               and m["content"] == "This task has no recorded completion time." for m in messages))
    print("THREAD journalClear", read(folder / (name + ".recovery.json"))["attempts"] == [])
    sidecar = folder / (name + "." + task + ".drafts.json")
    print("THREAD sidecar", sidecar.is_file())
    if not sidecar.is_file():
        raise ValueError()
    draft = read(sidecar)
    print("THREAD draftClear", draft["drafts"] == [])
    if not (len(messages) == 2 and messages[0]["role"] == "user" and messages[0]["content"] == prompt and
            messages[1]["role"] == "assistant" and messages[1].get("origin") == "ledger" and
            messages[1]["content"] == "This task has no recorded completion time." and
            read(folder / (name + ".recovery.json"))["attempts"] == [] and draft["drafts"] == []):
        raise ValueError()
    print("THREAD verified", True)


try:
    inspect()
except Exception:
    print("THREAD verified", False)
    sys.exit(1)

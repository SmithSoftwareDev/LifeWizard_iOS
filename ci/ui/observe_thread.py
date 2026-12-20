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

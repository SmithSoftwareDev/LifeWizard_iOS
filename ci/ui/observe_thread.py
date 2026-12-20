"""Temporary read-only check of the single fresh simulator from this UI job."""
import json
from pathlib import Path
import re
import subprocess
import sys
import uuid

root, = Path(sys.argv[1]).glob("lw.*/run.xcresult")
run = root.parent
signals = {"composer", "typed", "send", "original", "alert", "recovery", "draftError", "sendDisabled"}
signals.update(stage + "_" + field for stage in ("after", "dismissed") for field in (
    "exact", "unique", "label", "value", "static", "textView", "other", "button",
    "hittable", "onscreen", "contains", "echo", "empty", "latest"))
signals.update("firstIsTask isMain hit enabled view identified emptyTask sendEnabled taskExact stillFirst notEmpty prefix sameWidth suffix trimmed keyboard beforeError beforeAlert".split())
evidence = set()


def capture(*args):
    result = subprocess.run(["xcrun", *args], timeout=40, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, check=True)
    return result.stdout.decode("utf-8", errors="replace")


def observe(text):
    for name, value in re.findall(r"LW_THREAD_([a-zA-Z_]+)_([01])_END", text):
        if name in signals:
            evidence.add((name, value))


def read(path):
    if not path.is_file() or path.is_symlink() or path.stat().st_size > 65536:
        raise ValueError()
    return json.loads(path.read_bytes())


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
    for flag in "edit generation stale blocked incomingExact accepted writeIssue acceptedExact submission submittedExact".split():
        print("THREAD", flag, (data / "tmp" / ("LW-thread-" + flag)).is_file())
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
        return
    draft = read(sidecar)
    print("THREAD draftClear", draft["drafts"] == [])
    print("THREAD draftExact", any(d.get("text") == prompt for d in draft["drafts"]))


for name in ("apple-test.log", "steps-0.raw", "details-0.raw"):
    if (run / name).is_file():
        observe((run / name).read_text(errors="replace"))
try:
    observe(capture("xcresulttool", "get", "log", "--type", "console", "--path", root))
except Exception:
    pass
for name, value in sorted(evidence):
    print("THREAD", name, value)
try:
    inspect()
except Exception:
    print("THREAD storage unavailable")

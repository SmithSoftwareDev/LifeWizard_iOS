"""Independent offline structural and policy check. Does not authenticate the device."""
import json
import sys
from pathlib import Path

FILES = "aDirect aAtomic cDirect cAtomic noneDirect noneAtomic defaultToNone".split()
POLICY = ["a", "a", "c", "c", "unprotected", "unprotected", "unprotected"]
SIGNALS = {"resign", "background", "foreground", "active", "willLose", "didGain"}
TERMINAL = {"stopped", "expired", "deadline", "returned"}
KINDS = SIGNALS | TERMINAL | set("prepare created replaced ready arm deniedBudget tick attempt locked verify post writeError interrupted".split())
STAMPS = ("start", "beforeOpen", "afterOpen", "end")
CLASSES = {"a", "c", "unprotected", "missing", "error", "other"}


class Finding(Exception):
    pass


def require(condition, status="INVALID"):
    if not condition:
        raise Finding(status)


def unique(pairs):
    require(len(pairs) == len(dict(pairs)))
    return dict(pairs)


def parse(data):
    require(0 < len(data) <= 262144)
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique)


def keys(row, names):
    require(type(row) is dict and set(row) == set(names.split()))


def number(n, upper=604800000, lower=0):
    return type(n) is int and lower <= n <= upper


def validate_structure(doc):
    keys(doc, "schema events")
    require(type(doc["schema"]) is int and doc["schema"] == 2)
    events = doc["events"]
    require(type(events) is list and 0 < len(events) <= 129)
    elapsed = awake = 0

    def stamp(s):
        nonlocal elapsed, awake
        keys(s, "elapsed awake wall state available")
        require(type(s["available"]) is bool and number(s["state"], 2))
        require(number(s["elapsed"]) and number(s["awake"]) and number(s["wall"], 604800000, -604800000))
        require(s["elapsed"] >= elapsed and s["awake"] >= awake)
        require(s["awake"] - awake <= s["elapsed"] - elapsed + 50)
        elapsed, awake = s["elapsed"], s["awake"]

    for e in events:
        keys(e, "kind start files end")
        kind = e["kind"]
        require(kind in KINDS)
        stamp(e["start"])
        require(type(e["files"]) is list)
        count = 7 if kind in ("locked", "post") else int(kind in ("created", "replaced"))
        require(len(e["files"]) <= count)
        for r in e["files"]:
            keys(r, "file generation alias requested url manager start beforeOpen afterOpen end result")
            require(r["file"] in FILES and number(r["generation"], 2, 1) and number(r["alias"], 64))
            require(r["requested"] in POLICY + ["systemDefault"] and r["url"] in CLASSES and r["manager"] in CLASSES)
            for name in STAMPS:
                stamp(r[name])
            keys(r["result"], "access code")
            access, code = r["result"]["access"], r["result"]["code"]
            require(access in {"exact", "mismatch", "identityError", "openError", "readError", "closeError"})
            require(number(code, 255))
            if access in {"exact", "mismatch"}:
                require(code == 0)
            if access in {"openError", "readError", "closeError"}:
                require(code > 0)
        stamp(e["end"])
        require(len(e["files"]) == count, "INCOMPLETE")
    return events


def stable(event, locked):
    states = [event["start"], event["end"]]
    states.extend(row[k] for row in event["files"] for k in STAMPS)
    require(all(s["available"] is (not locked) and s["state"] == (2 if locked else 0) for s in states),
            "INVALID mixed availability or app state")


def policy(r, index, generation, locked=False):
    name = FILES[index]
    expected = "systemDefault" if index == 6 and generation == 1 else POLICY[index]
    require((r["file"], r["generation"], r["requested"]) == (name, generation, expected))
    require(r["alias"] != 0 and r["url"] in POLICY and r["manager"] in POLICY, "INCONCLUSIVE metadata or identity")
    require(r["url"] == r["manager"] and (expected == "systemDefault" or r["url"] == expected),
            "FAIL class mismatch")
    access, code = r["result"]["access"], r["result"]["code"]
    denied = access == "openError" and code in (1, 13)
    if locked and expected == "a":
        require(access not in ("exact", "mismatch"), "FAIL Class A accessible")
        require(denied, "INCONCLUSIVE no confirmed fresh open denial")
    else:
        require(not denied and access != "mismatch", "FAIL inaccessible control or changed contents")
        require(access == "exact", "INCONCLUSIVE read error")


def qualify(doc):
    events = validate_structure(doc)
    kinds = [e["kind"] for e in events]
    require(kinds[0] == "prepare" and events[0]["start"]["elapsed"] < 1000)
    require("interrupted" not in kinds and "writeError" not in kinds, "INCOMPLETE interrupted or write failed")
    require(len(events) >= 16, "INCOMPLETE")
    current = []
    for i in range(7):
        pair = events[1+2*i:3+2*i]
        require([e["kind"] for e in pair] == ["created", "replaced"])
        for g, e in enumerate(pair, 1):
            stable(e, False)
            policy(e["files"][0], i, g)
            require(e["files"][0]["alias"] not in current)
        first, second = [e["files"][0]["alias"] for e in pair]
        require((first != second) == (i in (1, 3, 5, 6)), "FAIL generation identity")
        current.append(second)
    require(kinds[15] == "ready")
    require("deniedBudget" not in kinds, "INCONCLUSIVE no background budget")
    require(len(events) >= 17, "INCOMPLETE")
    require(kinds[16] == "arm")
    for i in (0, 15, 16):
        stable(events[i], False)
    require(kinds.count("locked") <= 1 and kinds.count("attempt") <= 1 and kinds.count("post") <= 1)
    origin = events[16]["start"]["elapsed"]
    last = origin
    gap = 0
    gap_in_background = False
    background = False
    i = 17
    while i < len(events) and kinds[i] in SIGNALS | {"tick"}:
        gap = max(gap, events[i]["start"]["elapsed"] - last)
        gap_in_background |= background and events[i]["start"]["elapsed"] - last > 3500
        last = events[i]["end"]["elapsed"]
        if kinds[i] == "background":
            background = True
        elif kinds[i] in ("active", "foreground", "didGain"):
            background = False
        i += 1

    def check_batch(e, locked):
        stable(e, locked)
        require(e["end"]["elapsed"] - e["start"]["elapsed"] <= 2000, "INVALID gap within batch")
        for j, r in enumerate(e["files"]):
            require(r["alias"] == current[j], "INVALID file identity")
            policy(r, j, 2, locked)

    if "locked" not in kinds:
        if "attempt" in kinds:
            raise Finding("INCOMPLETE attempted without a full batch")
        if i < len(events):
            gap = max(gap, events[i]["start"]["elapsed"] - last)
        if kinds[-1] == "post":
            check_batch(events[-1], False)
        if gap_in_background or (gap > 3500 and background):
            raise Finding("SUSPENSION POSSIBLE timing gap without sample")
        require(any(k in TERMINAL for k in kinds), "INCOMPLETE")
        raise Finding("INCONCLUSIVE no unavailable batch")
    require(background and kinds[i:i+2] == ["attempt", "locked"])
    require("foreground" not in kinds[17:i] and "didGain" not in kinds[17:i])
    stable(events[i], True)
    locked = events[i+1]
    require(locked["end"]["elapsed"] - origin < 45000, "INVALID expired window")
    require(locked["end"]["elapsed"] - events[i]["start"]["elapsed"] <= 2000, "INVALID stalled attempt")
    check_batch(locked, True)
    require(kinds[-2:] == ["verify", "post"], "INCOMPLETE no post-unlock verification")
    require(all(k in SIGNALS for k in kinds[i+2:-2]))
    require("background" not in kinds[i+2:-2] and "willLose" not in kinds[i+2:-2], "INVALID multiple transitions")
    stable(events[-2], False)
    check_batch(events[-1], False)
    return "VALID relock evidence only"


def review(data):
    try:
        return qualify(parse(data))
    except Finding as e:
        return str(e)
    except (TypeError, KeyError, ValueError, RecursionError, IndexError, UnicodeError):
        return "INVALID"


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Use python3 review.py <one local synthetic report>")
    try:
        with Path(sys.argv[1]).open("rb") as stream:
            result = review(stream.read(262145))
    except OSError:
        sys.exit("INCOMPLETE report unavailable")
    print(result)
    if not result.startswith("VALID "):
        sys.exit("NO-GO" if result.startswith("FAIL") else "NOT VERIFIED")
    print("Requires independent device, source, operator and trial corroboration. No production clearance.")

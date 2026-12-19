"""Compare actual Xcode 26.2 XCTest identities, outcomes and destinations."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re

SUITES = json.loads(Path(__file__).with_name("required-tests.json").read_text())

def require(condition, message):
    if not condition:
        raise ValueError(message)

def check_destination(kind, summary, tree, destination):
    row, = summary["devicesAndConfigurations"]
    device, = tree["devices"]
    config, = tree["testPlanConfigurations"]
    require(config["configurationId"] and config["configurationId"] ==
            row["testPlanConfiguration"]["configurationId"], "Conflicting configuration")
    for actual in (row["device"], device):
        if kind == "mac":
            require(actual["platform"].casefold() == "macos", "Expected a native macOS run")
        else:
            require(actual["platform"] == "iOS Simulator" and destination and
                    actual["deviceId"].lower() == destination.lower(), "Wrong Simulator")
    return row


def case_identity(kind, node, parents):
    # Reuse exactly the same identity checks for failed and skipped leaves.
    bundle = "LifeWizardUITests" if kind == "ui" else "LifeWizardTests"
    require(len(parents) == 3 and parents[1]["name"] == bundle, "Wrong test bundle")
    suite = parents[-1]["name"]
    match = re.fullmatch(r"(test\w+)(?:\(\))?", node["name"])
    require(match, "Invalid case name")
    method = suite + "/" + match[1]
    require(node["nodeIdentifier"].removesuffix("()") == method, "Conflicting identifier")
    url = node["nodeIdentifierURL"].removesuffix("()")
    require(url.startswith("test://com.apple.xcode/") and
            url.endswith("/" + bundle + "/" + method), "Conflicting identifier URL")
    for index in (1, 2):
        group = parents[index]
        if "nodeIdentifierURL" in group:
            require(group["nodeIdentifierURL"] == url.rsplit("/", 3-index)[0],
                    "Conflicting group URL")
    return method


def validate(kind, summary, tree, destination):
    methods = SUITES[kind]
    row = check_destination(kind, summary, tree, destination)
    require(summary["result"] == "Passed" and summary["testFailures"] == [] and
            summary["totalTestCount"] == len(methods), "Incomplete or failed test run")
    for record in (row, summary):
        for key, value in (("passedTests", len(methods)), ("failedTests", 0),
                           ("skippedTests", 0), ("expectedFailures", 0)):
            require(type(record[key]) is int and record[key] == value, "Unexpected " + key)
    actual_methods = []
    def visit(node, parents=()):
        kind_name = node["nodeType"]
        require(node.get("result") in (None, "Passed"), "Failed test group or case")
        if kind_name == "Test Case":
            method = case_identity(kind, node, parents)
            require(node["result"] == "Passed" and not node.get("children"),
                    "Case did not pass exactly once")
            actual_methods.append(method)
            return
        expected = ({"Test Plan"}, {"UI test bundle"} if kind == "ui" else {"Unit test bundle"},
                    {"Test Suite"})
        require(len(parents) < 3 and kind_name in expected[len(parents)] and node.get("children"),
                "Unexpected XCTest hierarchy")
        for child in node["children"]:
            visit(child, parents + (node,))
    plan, = tree["testNodes"]
    visit(plan)
    require(Counter(actual_methods) == Counter(methods) and len(set(methods)) == len(methods),
            "Missing, unexpected or duplicate methods")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("kind", choices=SUITES)
    parser.add_argument("directory", type=Path, nargs="?")
    parser.add_argument("destination", nargs="?")
    args = parser.parse_args()
    if args.directory is None:
        target = "LifeWizardUITests" if args.kind == "ui" else "LifeWizardTests"
        for case in SUITES[args.kind]:
            print("-only-testing:" + target + "/" + case)
    else:
        def read(suffix):
            return json.loads((args.directory / (args.kind + "-" + suffix + ".json")).read_text())
        validate(args.kind, read("summary"), read("tests"), args.destination)
        print(f"{args.kind} passed {len(SUITES[args.kind])} required methods on the expected destination")

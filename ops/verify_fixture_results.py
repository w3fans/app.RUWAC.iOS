"""Check mandatory SSH fixture coverage in two completed simulator result bundles."""

import argparse
from collections import defaultdict
import json
from pathlib import Path
import re
import subprocess
from uuid import UUID


REQUIRED = {
    "SavedSSHTransportTests/testDeviceKeyAndReplyValidationAgainstLoopbackSSH",
    "SavedSSHTransportTests/testWindowAndPaneInventoryAgainstLoopbackSSH",
    "SavedSSHTransportTests/testPaneCaptureValidatesOutputAndSupportsLegacyPlainReply",
    "SavedSSHTransportTests/testInputChecksForegroundAndNeverContinuesAfterAnUncertainPaste",
    "SSHDiscoveryNavigationTests/testFirstUseVerifiesThenShowsReadOnlyPaneOutput",
    "SSHDiscoveryNavigationTests/testConfirmedInputLiveOutputAndReconnectPreserveTheDraft",
    "SSHDiscoveryNavigationTests/testChangedHostKeyBlocksBeforeAuthentication",
}


def xctest_cases(path, suite):
    source = path.read_text()
    names = re.findall(r"^\s*(?:@MainActor\s+)?func\s+(test\w+)\s*\(\s*\)", source, re.M)
    if not names or not re.search(rf"\bclass\s+{suite}\s*:\s*XCTestCase\b", source):
        raise ValueError(f"No fixture XCTest cases found in {path.name}")
    return {f"{suite}/{name}" for name in names}


def required_cases(root):
    cases = set(REQUIRED)
    for target, suite in (("RUWACTests", "SavedSSHTransportTests"),
                          ("RUWACUITests", "SSHDiscoveryNavigationTests")):
        path = root / target / f"{suite}.swift"
        cases.update(xctest_cases(path, suite))
    return cases


def check_lane(family, summary, report, required, *, complete=False):
    if summary.get("result") != "Passed" or any(
        summary.get(key) != 0 for key in ("failedTests", "skippedTests", "expectedFailures")
    ):
        raise ValueError(f"{family} run failed, skipped tests or lacks a complete summary")
    device, = report["devices"]
    if device["platform"] != "iOS Simulator" or not device["modelName"].startswith(family):
        raise ValueError(f"Expected one {family} simulator")
    identifier = UUID(device["deviceId"])
    outcomes = defaultdict(list)
    nodes = list(report["testNodes"])
    while nodes:
        node = nodes.pop()
        nodes.extend(node.get("children", []))
        if node["nodeType"] == "Test Case":
            key = node["nodeIdentifier"].removesuffix("()")
            outcomes[key].append(node["result"])
    for key in sorted(required):
        if outcomes[key] != ["Passed"]:
            raise ValueError(f"{family} requires exactly one passing result for {key}")
    if complete:
        if outcomes.keys() != required:
            raise ValueError(f"{family} reported unexpected test cases: {', '.join(sorted(outcomes.keys() - required))}")
        if any(summary.get(key) != len(required) for key in ("passedTests", "totalTestCount")):
            raise ValueError(f"{family} summary does not match the {len(required)} named passes")
    return identifier


def read_result(bundle, kind):
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", kind, "--path", bundle],
        check=True, capture_output=True, timeout=120,
    )
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iphone", required=True, metavar="BUNDLE")
    parser.add_argument("--ipad", required=True, metavar="BUNDLE")
    args = parser.parse_args()
    devices = set()
    try:
        required = required_cases(Path(__file__).resolve().parents[1])
        for family, bundle in (("iPhone", args.iphone), ("iPad", args.ipad)):
            devices.add(check_lane(family, read_result(bundle, "summary"), read_result(bundle, "tests"), required))
        if len(devices) != 2:
            raise ValueError("Both runs reported the same simulator ID")
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Fixture qualification failed: {error}\n")
    print(f"Verified {len(required)} mandatory SSH fixture tests on each simulator family.")


if __name__ == "__main__":
    main()

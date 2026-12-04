#!/usr/bin/env python3
"""Run the exact iOS source on an assigned iPhone and iPad simulator."""

import argparse
import hashlib
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

from verify_fixture_results import check_lane, required_cases, xctest_cases
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]


class Rejected(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Rejected(message)


def command(arguments, *, cwd=ROOT, output=None, env=None, timeout=60):
    name = output.name if output else Path(arguments[0]).name
    with (output.open("xb") if output else open(os.devnull, "wb")) as log:
        try:
            result = subprocess.run(
                arguments, cwd=cwd, env=env, timeout=timeout, check=True,
                stdout=log if output else subprocess.PIPE,
                stderr=subprocess.STDOUT if output else subprocess.DEVNULL,
            )
        except subprocess.CalledProcessError as error:
            raise Rejected(f"{name} exited with status {error.returncode}.") from error
        except (OSError, subprocess.SubprocessError) as error:
            raise Rejected(f"{name} did not complete successfully.") from error
    return result.stdout


@contextmanager
def fixture_environment(source, output):
    with tempfile.TemporaryDirectory(dir=output) as temp:
        state = Path(temp) / "fixture"
        process = subprocess.Popen([sys.executable, "-B", source / "tests/ssh_discovery_fixture.py", state],
                                   cwd=source, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            manifest = state / "manifest.json"
            deadline = time.monotonic() + 15
            while not manifest.is_file():
                require(process.poll() is None and time.monotonic() < deadline,
                        "The loopback SSH fixture did not start. Check the Python fixture dependencies.")
                time.sleep(0.05)
            yield dict(os.environ, TEST_RUNNER_RUWAC_SSH_FIXTURE=manifest.read_text())
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


def select_devices(inventory, iphone, ipad):
    devices = {
        str(UUID(device["udid"])): device
        for runtime, rows in inventory["devices"].items() if ".iOS-" in runtime
        for device in rows if device.get("isAvailable")
    }
    result = {}
    for name, identifier, family in (("iphone", iphone, "iPhone"), ("ipad", ipad, "iPad")):
        device = devices.get(str(UUID(identifier)))
        require(device is not None, f"The assigned {family} simulator is unavailable.")
        require(device["deviceTypeIdentifier"].startswith(f"com.apple.CoreSimulator.SimDeviceType.{family}"),
                f"The assigned {family} simulator has the wrong device family.")
        result[name] = device["udid"]
    return result


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def result_tree_digest(bundle):
    digest = hashlib.sha256()
    for path in sorted(bundle.rglob("*")):
        if path.is_symlink():
            raise Rejected("The Xcode result bundle contains a symbolic link.")
        if path.is_file():
            relative = path.relative_to(bundle).as_posix()
            digest.update(relative.encode() + b"\0" + sha256(path).encode() + b"\n")
    return digest.hexdigest()


def json_file(path, content):
    pending = path.with_suffix(".json.tmp")
    pending.write_text(json.dumps(content, indent=2) + "\n")
    pending.replace(path)


def simulator_cases(source):
    cases = required_cases(source)
    for suite in ("HostNavigationTests", "HostCatalogNavigationTests"):
        cases.update(xctest_cases(source / "RUWACUITests" / f"{suite}.swift", suite))
    for target in ("RUWACTests", "RUWACUITests"):
        for path in sorted((source / target).rglob("*.swift")):
            contents = path.read_text()
            suite = path.stem
            xctest_suites = re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", contents)
            if xctest_suites:
                require(xctest_suites == [suite], f"Unrecognized XCTest suite layout in {path.name}.")
                cases.update(xctest_cases(path, suite))
            annotations = re.findall(r"^\s*(?:@MainActor\s+)?@Test\b", contents, re.M)
            if annotations:
                names = re.findall(
                    r"^\s*(?:@MainActor\s+)?@Test(?:\([^\n]*\))?\s+"
                    r"(?:@MainActor\s+)?func\s+(\w+)\(\s*\)", contents, re.M,
                )
                require(not xctest_suites and re.search(rf"\bstruct\s+{re.escape(suite)}\b", contents)
                        and len(set(names)) == len(annotations),
                        f"Unrecognized Swift Testing declarations in {path.name}.")
                cases.update(f"{suite}/{name}" for name in names)
    return cases


def run_lane(name, identifier, source, output, env, lock, required):
    bundle = output / f"{name}.xcresult"
    path = output / f"{name}-xcodebuild.log"
    generated_lock = source / "RUWAC.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    summary_path = output / f"{name}-summary.json"
    tests_path = output / f"{name}-tests.json"
    record = {"status": "failed", "device_id": identifier, "evidence_sha256": {}}
    try:
        require(sha256(generated_lock) == lock, "The generated Swift package lock changed before the test lane.")
        try:
            command(
                ["xcodebuild", "-project", "RUWAC.xcodeproj", "-scheme", "RUWAC", "-configuration", "Debug",
                 "-destination", f"platform=iOS Simulator,id={identifier}", "-resultBundlePath", str(bundle),
                 "-derivedDataPath", str(output / f"{name}-derived"), "-parallel-testing-enabled", "NO",
                 "-hideShellScriptEnvironment", "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile",
                 "-clonedSourcePackagesDirPath", str(output / "packages"), "test"],
                cwd=source, output=path, env=env, timeout=3600,
            )
        except Rejected as error:
            record["issue"] = str(error)

        require(bundle.is_dir() and not bundle.is_symlink(), "The Xcode result bundle is missing or invalid.")
        record["result_bundle"] = bundle.name
        summary = json.loads(command(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)]))
        json_file(summary_path, summary)
        report = json.loads(command(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(bundle)]))
        json_file(tests_path, report)
        if "issue" not in record:
            require(sha256(generated_lock) == lock, "Xcode changed the locked Swift package versions.")
            try:
                actual = check_lane("iPhone" if name == "iphone" else "iPad",
                                    summary, report, required, complete=True)
            except ValueError as error:
                raise Rejected(str(error)) from error
            require(actual == UUID(identifier), "The result used a different simulator.")
            record["required_passes"] = sorted(required)
            record["status"] = "passed"
    except (Rejected, OSError, KeyError, ValueError, TypeError) as error:
        record.setdefault("issue", str(error) if isinstance(error, Rejected) else "Invalid or missing Xcode evidence.")
    try:
        if "result_bundle" in record:
            # xcresulttool can reindex the bundle while exporting its reports.
            record["result_tree_sha256"] = result_tree_digest(bundle)
        for item in (path, summary_path, tests_path):
            if item.is_file():
                record["evidence_sha256"][item.name] = sha256(item)
    except (OSError, Rejected):
        record["status"] = "failed"
        record.setdefault("issue", "Could not checksum simulator evidence.")
    return record


def verified_source(commit):
    require(re.fullmatch(r"[0-9a-f]{40}", commit), "Provide an exact full source commit.")
    commit = command(["git", "rev-parse", "--verify", f"{commit}^{{commit}}"]).decode().strip()
    tree = command(["git", "rev-parse", f"{commit}^{{tree}}"]).decode().strip()
    return commit, tree


def verify_receipt(args):
    commit, tree = verified_source(args.commit)
    output = args.output.resolve()
    require(ROOT in output.parents, "Use an evidence directory inside the project checkout.")
    receipt = json.loads((output / "receipt.json").read_bytes())
    require(receipt["schema"] == 1 and receipt["status"] == "passed" and receipt["stage"] == "complete",
            "The receipt does not record a completed passing run.")
    require(receipt["source_commit"] == commit and receipt["source_tree"] == tree,
            "The receipt identifies a different source tree.")
    lock = command(["git", "show", f"{commit}:Package.resolved"])
    require(receipt["swift_package_lock_sha256"] == hashlib.sha256(lock).hexdigest(),
            "The receipt identifies a different dependency lock.")

    with tempfile.TemporaryDirectory(dir=ROOT) as work:
        source = Path(work)
        archive = source / "tests.tar"
        command(["git", "archive", commit, "RUWACTests", "RUWACUITests"], output=archive)
        command(["tar", "-xf", str(archive), "-C", str(source)])
        required = simulator_cases(source)

    devices = {"iphone": (UUID(args.iphone), "iPhone"), "ipad": (UUID(args.ipad), "iPad")}
    require(devices["iphone"][0] != devices["ipad"][0], "Assign distinct iPhone and iPad simulators.")
    lanes = receipt["simulator_lanes"]
    require(lanes.keys() == devices.keys(), "The receipt must include both simulator lanes.")
    for name, (identifier, family) in devices.items():
        lane = lanes[name]
        require(lane["status"] == "passed" and UUID(lane["device_id"]) == identifier,
                f"The receipt does not show a pass on the assigned {family} simulator.")
        reports = {}
        for kind in ("summary", "tests"):
            filename = f"{name}-{kind}.json"
            data = (output / filename).read_bytes()
            require(hashlib.sha256(data).hexdigest() == lane["evidence_sha256"][filename],
                    f"The {filename} digest does not match the receipt.")
            reports[kind] = json.loads(data)
        try:
            actual = check_lane(family, reports["summary"], reports["tests"], required, complete=True)
        except ValueError as error:
            raise Rejected(str(error)) from error
        require(actual == identifier, f"The {family} reports identify a different simulator.")
    print(f"Verified the exported reports for {len(required)} named tests on each assigned simulator at {commit}.")
    return True


def verify(args):
    require(sys.platform == "darwin", "An authorized macOS/Xcode runner is required.")
    commit, tree = verified_source(args.commit)
    output = args.output.resolve()
    require(ROOT in output.parents, "Use a new evidence directory inside the project checkout.")
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    receipt_path = output / "receipt.json"
    receipt = {
        "schema": 1, "status": "incomplete", "stage": "simulator-selection",
        "source_commit": commit, "source_tree": tree, "verifier_sha256": sha256(Path(__file__)),
        "simulator_lanes": {},
    }
    json_file(receipt_path, receipt)
    try:
        inventory = json.loads(command(["xcrun", "simctl", "list", "devices", "available", "--json"]))
        devices = select_devices(inventory, args.iphone, args.ipad)
        receipt["stage"] = "source-snapshot"
        snapshot = output / "source.tar"
        source = output / "source"
        source.mkdir()
        command(["git", "archive", commit], output=snapshot)
        receipt["source_archive_sha256"] = sha256(snapshot)
        command(["tar", "-xf", str(snapshot), "-C", str(source)])
        lock = sha256(source / "Package.resolved")
        receipt["swift_package_lock_sha256"] = lock
        receipt["stage"] = "toolchain"
        receipt["xcode"] = command(["xcodebuild", "-version"]).decode().strip()
        receipt["xcodegen"] = command(["xcodegen", "--version"]).decode().strip()
        receipt["stage"] = "project-generation"
        json_file(receipt_path, receipt)
        command(["xcodegen", "generate", "--spec", "project.yml"], cwd=source, output=output / "xcodegen.log")
        generated = source / "RUWAC.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        require(sha256(generated) == lock, "Generation changed the Swift package lock.")
        required = simulator_cases(source)
        for name, identifier in devices.items():
            receipt["stage"] = name
            json_file(receipt_path, receipt)
            with fixture_environment(source, output) as env:
                receipt["simulator_lanes"][name] = run_lane(name, identifier, source, output, env, lock, required)
            json_file(receipt_path, receipt)
    except (Rejected, OSError, ValueError, KeyError, TypeError) as error:
        receipt["status"] = "failed"
        receipt["failure_type"] = type(error).__name__
        json_file(receipt_path, receipt)
        raise
    passed = all(lane["status"] == "passed" for lane in receipt["simulator_lanes"].values())
    receipt["status"] = "passed" if passed else "failed"
    receipt["stage"] = "complete"
    json_file(receipt_path, receipt)
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--verify-receipt", action="store_true", help="Check previously exported simulator reports")
    parser.add_argument("--commit", required=True)
    parser.add_argument("--iphone", required=True, help="Assigned iPhone simulator UDID")
    parser.add_argument("--ipad", required=True, help="Assigned iPad simulator UDID")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        passed = verify_receipt(args) if args.verify_receipt else verify(args)
        return 0 if passed else 1
    except (Rejected, OSError, ValueError, KeyError, TypeError) as error:
        print(f"Simulator verification failed: {error}" if isinstance(error, Rejected)
              else "Simulator verification failed: invalid or unavailable input.", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())

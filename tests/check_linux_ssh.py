"""Build and run the app's protocol, terminal-output and SSH transport suites on Linux with Swift 6 and Paramiko."""
import argparse
from collections import Counter
from contextlib import nullcontext

from live_ssh_pty import live_daemon
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
APP_FILES = [ROOT / "RUWAC/TerminalOutput.swift", ROOT / "RUWAC/Hosts/SavedHost.swift",
             *sorted((ROOT / "RUWAC/Protocol").glob("*.swift"))]
MODEL_SUITES = ["RuwacProtocolTests", "TerminalOutputTests", "TerminalDeliveryJournalTests"]
for model, suite in [
    ("PaneAudioFocus.swift", "PaneAudioFocusTests"),
    ("Hosts/PaneSpeechDraft.swift", "PaneDictationTests"),
    ("Hosts/OpenHostTabs.swift", "OpenHostTabsTests"),
    ("Hosts/HostImportPlan.swift", "SocketCatalogTests"),
]:
    path = ROOT / "RUWAC" / model
    if path.exists():
        APP_FILES.append(path)
        MODEL_SUITES.append(suite)

if (ROOT / "RUWAC/Hosts/HostImportFile.swift").is_file():
    APP_FILES.extend(ROOT / "RUWAC/Hosts" / name for name in ("HostImport.swift", "HostCatalog.swift"))
    MODEL_SUITES.append("HostCatalogTests")


def stage_source(path, directory):
    # SwiftPM compares timestamps in its incremental build. Git revisions can supply older mtimes.
    destination = directory / path.name
    contents = path.read_bytes()
    if not destination.exists() or destination.read_bytes() != contents:
        destination.write_bytes(contents)


def verify_model_cases(sources, output):
    expected = Counter()
    for path in sources:
        source = path.read_text()
        names = re.findall(r"^\s*(?:@MainActor\s+)?@Test(?:\([^\n]*\))?\s+(?:@MainActor\s+)?func\s+(\w+)\(", source, re.M)
        declarations = re.findall(r"^\s*(?:@MainActor\s+)?@Test\b", source, re.M)
        if not names or len(names) != len(declarations):
            raise RuntimeError(f"Unrecognized Swift Testing declaration in {path.name}")
        if f"Suite {path.stem} passed" not in output:
            raise RuntimeError(f"Missing Swift Testing suite pass: {path.stem}")
        expected.update(names)
    passed = Counter(re.findall(r"^✔ Test (\w+)\(\) passed after ", output, re.M))
    if passed != expected:
        raise RuntimeError(f"Swift model case receipt mismatch: missing {dict(expected - passed)}, "
                           f"unexpected {dict(passed - expected)}")


def pins(path):
    return {entry["identity"]: (entry["location"], entry["state"]["version"], entry["state"]["revision"])
            for entry in json.loads(path.read_text())["pins"]}


def prepare(package, live=False, allow_input=False):
    source = package / "Sources/RUWAC"
    tests = package / "Tests/TransportTests"
    source.mkdir(parents=True, exist_ok=True)
    tests.mkdir(parents=True, exist_ok=True)
    for path in APP_FILES:
        stage_source(path, source)
    test_file = ROOT / "RUWACTests/SavedSSHTransportTests.swift"
    stage_source(test_file, tests)
    if allow_input:
        stage_source(ROOT / "tests/LiveSSHPasteTests.swift", tests)
    if live:
        stage_source(ROOT / "tests/LiveSSHPTYTests.swift", tests)
    for name in MODEL_SUITES:
        stage_source(ROOT / "RUWACTests" / f"{name}.swift", tests)
    lock = ROOT / "Package.resolved"
    deps = pins(lock)
    direct = ["swift-nio", "swift-nio-ssh", "swift-crypto"]
    definitions = ",\n".join(f'        .package(url: "{deps[name][0]}", exact: "{deps[name][1]}")' for name in direct)
    (package / "Package.swift").write_text("""// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "TransportAcceptance",
    dependencies: [
""" + definitions + """
    ],
    targets: [
        .target(name: "RUWAC", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"), .product(name: "Crypto", package: "swift-crypto")
        ], sources: """ + json.dumps([path.name for path in APP_FILES]) + """),
        .testTarget(name: "TransportTests", dependencies: ["RUWAC"], sources: """
        + json.dumps([test_file.name, *(name + ".swift" for name in MODEL_SUITES)] + (["LiveSSHPTYTests.swift"] if live else [])
                     + (["LiveSSHPasteTests.swift"] if allow_input else [])) + """)
    ])
""")
    shutil.copy2(lock, package / "Package.resolved")
    return deps, set(re.findall(r"^    func (test\w+)\(", test_file.read_text(), re.M))


def verify(build_root, daemon=None, allow_input=False):
    package = build_root / "package"
    expected, cases = prepare(package, daemon is not None, allow_input)
    command = ["swift", "build", "--package-path", package, "--scratch-path", build_root / "build",
               "--cache-path", build_root / "cache", "--config-path", build_root / "config",
               "--security-path", build_root / "security", "--only-use-versions-from-resolved-file", "-j", "1"]
    subprocess.run([*command, "--build-tests"], check=True)
    if pins(package / "Package.resolved") != expected:
        raise RuntimeError("The transport suite did not resolve the application's pinned revisions")
    bin_dir = Path(subprocess.check_output([*command, "--show-bin-path"], text=True).strip())
    shutil.copy2(ROOT / "RUWAC/Resources/FixtureReplies.json", bin_dir)
    shutil.copy2(ROOT / "RUWAC/Resources/saved-threads.py", bin_dir)
    lane = live_daemon(daemon, ROOT, allow_input=allow_input) if daemon else nullcontext(())
    with lane as fixture_args, tempfile.TemporaryDirectory(dir=build_root) as temp:
        state = Path(temp) / "fixture"
        fixture = subprocess.Popen([sys.executable, "-B", ROOT / "tests/ssh_discovery_fixture.py", state, *fixture_args])
        try:
            manifest = state / "manifest.json"
            deadline = time.monotonic() + 10
            while not manifest.is_file():
                if fixture.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Loopback fixture did not start")
                time.sleep(.025)
            result = subprocess.run(["swift", "test", *command[2:], "--skip-build"],
                                    env=dict(os.environ, RUWAC_SSH_FIXTURE=manifest.read_text()),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
            print(result.stdout, end="")
            result.check_returncode()
            passed = set(re.findall(r"Test Case 'SavedSSHTransportTests\.(test\w+)' passed", result.stdout))
            if not cases or passed != cases:
                raise RuntimeError(f"Missing SSH transport passes: {sorted(cases - passed)}")
            verify_model_cases([ROOT / "RUWACTests" / f"{name}.swift" for name in MODEL_SUITES], result.stdout)
            audit = [json.loads(line) for line in (state / "audit.jsonl").read_text().splitlines()]
            probes = {"pin-probe", "pin-password", "pin-device-key"}
            if any(row.get("username") in probes for row in audit):
                raise RuntimeError("The SSH fixture received credentials or a request before host-key approval")
            if not any(row["event"] == "publickey" and row.get("accepted") for row in audit):
                raise RuntimeError("Missing authenticated SSH key exchange")
            if daemon:
                name = "LiveSSHPTYTests.testFreshSSHConnectionFindsBothOriginalDaemonPTYs"
                if f"Test Case '{name}' passed" not in result.stdout:
                    raise RuntimeError("Missing real-daemon SSH reconnect receipt")
                logins = sum(row["event"] == "password" and row.get("username") == "live-pty"
                             and row.get("accepted") is True for row in audit)
                if logins < 2:
                    raise RuntimeError("The live PTYs were not observed across separate SSH sign-ins")
                print("Verified both existing RUWAC PTYs across fresh pinned SSH connections.")
            if allow_input:
                name = "LiveSSHPasteTests.testSeparateEnterReachesOnlyTheReviewedPTY"
                if f"Test Case '{name}' passed" not in result.stdout:
                    raise RuntimeError("Missing real-daemon SSH paste and Enter receipt")
            print(f"Verified {len(passed)} Swift transport tests on loopback SSH.")
        finally:
            fixture.terminate()
            try:
                fixture.wait(timeout=5)
            except subprocess.TimeoutExpired:
                fixture.kill()
                fixture.wait(timeout=3)
    if allow_input:
        print("Verified exact bracketed paste bytes, one separately approved Enter on PTY A, and zero input on PTY B.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / ".artifacts/linux-ssh",
                        help="Dedicated project directory for SwiftPM dependencies and build products")
    parser.add_argument("--live-daemon", type=Path, help="Also test fresh SSH connections to an isolated local RUWAC daemon")
    parser.add_argument("--live-input", action="store_true", help="Also test the fixed reviewed paste on generated PTY A")
    args = parser.parse_args()
    if args.live_input and not args.live_daemon:
        parser.error("--live-input requires --live-daemon")
    verify(args.build_dir.resolve(), args.live_daemon, args.live_input)

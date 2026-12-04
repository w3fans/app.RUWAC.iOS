import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ops"))
spec = importlib.util.spec_from_file_location("simulator_receipt", ROOT / "ops/verify-simulators.py")
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
sys.path.pop(0)


class SimulatorSourceReceiptTests(unittest.TestCase):
    def test_full_lanes_reject_missing_host_and_key_cases(self):
        import shutil
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            for target in ("RUWACTests", "RUWACUITests"):
                shutil.copytree(ROOT / target, source / target)
            key_file = source / "RUWACTests/PhoneSSHKeyTests.swift"
            key_file.write_text("final class PhoneSSHKeyTests: XCTestCase {\n"
                                "    func testStoredKey() throws {}\n}\n")
            required = runner.simulator_cases(source)
            summary = dict(result="Passed", failedTests=0, skippedTests=0, expectedFailures=0)
            for family in ("iPhone", "iPad"):
                def report(cases):
                    return dict(devices=[dict(platform="iOS Simulator", modelName=family,
                                              deviceId=str(UUID(int=1)))],
                                testNodes=[dict(nodeType="Test Case", nodeIdentifier=name,
                                                result="Passed") for name in cases])
                runner.check_lane(family, summary, report(required), required)
                for suite in ("HostCatalogNavigationTests", "HostNavigationTests", "PhoneSSHKeyTests"):
                    missing = next(name for name in sorted(required) if name.startswith(suite + "/"))
                    with self.subTest(family=family, missing=missing), self.assertRaisesRegex(ValueError, missing):
                        runner.check_lane(family, summary, report(required - {missing}), required)

    def test_full_lanes_require_swift_testing_and_all_xctest_suites(self):
        required = runner.simulator_cases(ROOT)
        new_coverage = {
            "TerminalDeliveryJournalTests/markerIsDurableAndBoundToTheExactPinnedRouteAndProcess",
            "TerminalOutputTests/readAloudChunksTheFullVisibleSnapshotWithoutBreakingGraphemes",
        }
        for suite in ("SavedHostPasswordTests", "SupportIncidentsTests"):
            new_coverage.update(runner.xctest_cases(ROOT / "RUWACTests" / f"{suite}.swift", suite))
        self.assertTrue(new_coverage <= required)
        self.assertFalse(new_coverage & runner.required_cases(ROOT))
        summary = dict(result="Passed", failedTests=0, skippedTests=0, expectedFailures=0,
                       passedTests=len(required), totalTestCount=len(required))
        for family in ("iPhone", "iPad"):
            device = dict(platform="iOS Simulator", modelName=family, deviceId=str(UUID(int=1)))
            nodes = [dict(nodeType="Test Case", nodeIdentifier=name + "()", result="Passed")
                     for name in sorted(required)]
            report = dict(devices=[device], testNodes=nodes)
            runner.check_lane(family, summary, report, required, complete=True)
            for missing in sorted(new_coverage):
                incomplete = [node for node in nodes if node["nodeIdentifier"] != missing + "()"]
                with self.subTest(family=family, missing=missing), self.assertRaisesRegex(ValueError, missing):
                    runner.check_lane(family, summary, dict(report, testNodes=incomplete),
                                      required, complete=True)
            with self.assertRaisesRegex(ValueError, "summary does not match"):
                runner.check_lane(family, dict(summary, passedTests=79), report, required, complete=True)
            extra = dict(nodeType="Test Case", nodeIdentifier="Unexpected/example()", result="Passed")
            with self.assertRaisesRegex(ValueError, "unexpected test cases"):
                runner.check_lane(family, summary, dict(report, testNodes=nodes + [extra]),
                                  required, complete=True)

    def test_source_discovery_reports_unsupported_swift_testing_declarations(self):
        import shutil
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            for target in ("RUWACTests", "RUWACUITests"):
                shutil.copytree(ROOT / target, source / target)
            path = source / "RUWACTests/ParameterizedTests.swift"
            path.write_text("struct ParameterizedTests {\n"
                            "    @Test(arguments: [1, 2]) func checks(_ value: Int) {}\n"
                            "}\n")
            with self.assertRaisesRegex(runner.Rejected, "ParameterizedTests.swift"):
                runner.simulator_cases(source)

    def test_offline_review_uses_committed_cases_and_matches_report_digests(self):
        import hashlib
        from types import SimpleNamespace

        commit = runner.command(["git", "rev-parse", "HEAD"]).decode().strip()
        _, tree = runner.verified_source(commit)
        lock = runner.command(["git", "show", f"{commit}:Package.resolved"])
        required = runner.simulator_cases(ROOT)
        summary = dict(result="Passed", failedTests=0, skippedTests=0, expectedFailures=0,
                       passedTests=len(required), totalTestCount=len(required))
        cases = [dict(nodeType="Test Case", nodeIdentifier=name + "()", result="Passed")
                 for name in sorted(required)]
        phone, tablet = map(str, (UUID(int=1), UUID(int=2)))
        with tempfile.TemporaryDirectory(dir=ROOT) as temp:
            output = Path(temp)
            args = SimpleNamespace(output=output, commit=commit, iphone=phone, ipad=tablet)
            lanes = {}
            reports = {}
            for name, family, identifier in (("iphone", "iPhone", phone), ("ipad", "iPad", tablet)):
                reports[name] = dict(devices=[dict(platform="iOS Simulator", modelName=family,
                                                   deviceId=identifier)], testNodes=cases)
                evidence = {}
                for kind, payload in (("summary", summary), ("tests", reports[name])):
                    path = output / f"{name}-{kind}.json"
                    runner.json_file(path, payload)
                    evidence[path.name] = runner.sha256(path)
                lanes[name] = dict(status="passed", device_id=identifier, evidence_sha256=evidence)
            receipt = dict(schema=1, status="passed", stage="complete", source_commit=commit, source_tree=tree,
                           swift_package_lock_sha256=hashlib.sha256(lock).hexdigest(), simulator_lanes=lanes)
            receipt_path = output / "receipt.json"
            runner.json_file(receipt_path, receipt)
            self.assertTrue(runner.verify_receipt(args))

            runner.json_file(receipt_path, dict(receipt, source_tree="0" * 40))
            with self.assertRaisesRegex(runner.Rejected, "different source tree"):
                runner.verify_receipt(args)
            runner.json_file(receipt_path, receipt)

            missing = next(node["nodeIdentifier"] for node in cases
                           if node["nodeIdentifier"].startswith("TerminalOutputTests/readAloud"))
            shortened = [node for node in cases if node["nodeIdentifier"] != missing]
            path = output / "ipad-tests.json"
            runner.json_file(path, dict(reports["ipad"], testNodes=shortened))
            with self.assertRaisesRegex(runner.Rejected, "digest does not match"):
                runner.verify_receipt(args)
            lanes["ipad"]["evidence_sha256"][path.name] = runner.sha256(path)
            runner.json_file(receipt_path, receipt)
            with self.assertRaisesRegex(runner.Rejected, "iPad requires exactly one passing result"):
                runner.verify_receipt(args)

    def test_device_selection_rejects_reversed_families(self):
        phone, tablet = map(str, (UUID(int=1), UUID(int=2)))
        def device(udid, family):
            return dict(udid=udid, isAvailable=True,
                        deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType." + family)
        inventory = {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
            device(phone, "iPhone"), device(tablet, "iPad")]}}
        self.assertEqual(runner.select_devices(inventory, phone, tablet), {"iphone": phone, "ipad": tablet})
        with self.assertRaises(runner.Rejected):
            runner.select_devices(inventory, tablet, phone)

    def test_lane_requires_successful_build_and_assigned_simulator(self):
        phone = str(UUID(int=1))
        case = "ExampleTests/testFixture"
        for status, device, outcome in ((0, phone, "passed"), (65, phone, "failed"),
                                        (0, str(UUID(int=2)), "failed")):
            with self.subTest(status=status, device=device), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                lock = root / "RUWAC.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
                lock.parent.mkdir(parents=True)
                lock.write_bytes(b"fixture lock")

                def command(args, **options):
                    if args[0] == "xcodebuild":
                        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", args)
                        options["output"].write_text("generated log")
                        bundle = root / "iphone.xcresult"
                        bundle.mkdir()
                        (bundle / "database.sqlite3").write_bytes(b"before export")
                        if status:
                            raise runner.Rejected("xcodebuild exited with status 65.")
                    elif "summary" in args:
                        (root / "iphone.xcresult" / "database.sqlite3").write_bytes(b"after export")
                        return json.dumps(dict(result="Passed", failedTests=0, skippedTests=0,
                                               expectedFailures=0, passedTests=1, totalTestCount=1)).encode()
                    else:
                        return json.dumps(dict(devices=[dict(platform="iOS Simulator", modelName="iPhone",
                                                            deviceId=device)],
                                               testNodes=[dict(nodeType="Test Case", nodeIdentifier=case,
                                                               result="Passed")])).encode()

                with patch.object(runner, "command", side_effect=command):
                    record = runner.run_lane("iphone", phone, root, root, {}, runner.sha256(lock), {case})
                self.assertEqual(record["status"], outcome)
                self.assertEqual(record["result_tree_sha256"], runner.result_tree_digest(root / "iphone.xcresult"))
                self.assertEqual(record["evidence_sha256"]["iphone-xcodebuild.log"],
                                 runner.sha256(root / "iphone-xcodebuild.log"))
                self.assertEqual(record.get("required_passes"), [case] if outcome == "passed" else None)

    def test_device_lanes_use_independent_loopback_fixtures_and_remove_their_manifests(self):
        import socket
        identities = []
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp)
            for _ in range(2):
                with runner.fixture_environment(ROOT, output) as env:
                    manifest = json.loads(env["TEST_RUNNER_RUWAC_SSH_FIXTURE"])
                    identities.append((manifest["fingerprint"], manifest["password"]))
                    self.assertTrue(list(output.rglob("manifest.json")))
                self.assertEqual(list(output.iterdir()), [])
                with self.assertRaises(OSError):
                    socket.create_connection(("127.0.0.1", manifest["port"]), timeout=1)
        self.assertNotEqual(identities[0][0], identities[1][0])
        self.assertNotEqual(identities[0][1], identities[1][1])

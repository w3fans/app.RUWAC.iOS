from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "RUWAC/Resources/remote-ruwac-packages.py"
SPEC = spec_from_file_location("ruwac_packages", SCRIPT)
PACKAGES = module_from_spec(SPEC)
SPEC.loader.exec_module(PACKAGES)


class PackageContractTests(unittest.TestCase):
    def test_inspection_never_enters_the_mutation_lane(self):
        with patch.object(PACKAGES, "default_binary", return_value="/usr/bin/ruwac"), \
                patch.object(PACKAGES, "distribution_install", return_value=True), \
                patch.object(PACKAGES, "fedora_copr_supported", return_value=True), \
                patch.object(PACKAGES, "copr_setup") as transaction:
            self.assertEqual(PACKAGES.package_operation("inspect"),
                             {"supported": True, "installed": True, "managed": True})
            transaction.assert_not_called()

    def test_install_and_maintenance_require_distinct_observed_package_state(self):
        with patch.object(PACKAGES, "fedora_copr_supported", return_value=True), \
                patch.object(PACKAGES, "default_binary", return_value="/usr/bin/ruwac"), \
                patch.object(PACKAGES, "copr_setup") as transaction:
            with self.assertRaisesRegex(RuntimeError, "already installed"):
                PACKAGES.package_operation("install")
            transaction.assert_not_called()
        with patch.object(PACKAGES, "fedora_copr_supported", return_value=True), \
                patch.object(PACKAGES, "default_binary", return_value=None), \
                patch.object(PACKAGES, "copr_setup") as transaction:
            with self.assertRaisesRegex(RuntimeError, "No current RUWAC"):
                PACKAGES.package_operation("maintain")
            transaction.assert_not_called()

    def test_legacy_repo_stays_enabled_until_the_new_package_is_verified(self):
        old = PACKAGES.LEGACY_COPR_PROJECT
        new = PACKAGES.COPR_PROJECT
        requests = []

        def run(args, timeout=120):
            requests.append(args)
            if args[:4] == ["dnf", "-q", "repolist", "--enabled"]:
                output = f"fedora Fedora\n{PACKAGES.LEGACY_COPR_REPO} old\n".encode()
                return subprocess.CompletedProcess(args, 0, output, b"")
            if args[:2] == ["rpm", "-q"]:
                return subprocess.CompletedProcess(args, 0, b"", b"")
            return subprocess.CompletedProcess(args, 0, b"", b"")

        with patch.object(PACKAGES, "fedora_copr_supported", return_value=True), \
                patch.object(PACKAGES, "distribution_install", side_effect=[False, False, False]), \
                patch.object(PACKAGES, "package_run", side_effect=run):
            receipt = PACKAGES.copr_setup("/usr/bin/ruwac")
        self.assertFalse(receipt["changed"])
        self.assertIn("ownership could not be verified", receipt["status"])
        self.assertIn(["sudo", "-n", "dnf", "-y", "copr", "enable", new], requests)
        self.assertNotIn(["sudo", "-n", "dnf", "copr", "disable", old], requests)
        self.assertTrue(any("ruwac-desktop" in argv and "upgrade" in argv for argv in requests))


if __name__ == "__main__":
    unittest.main()

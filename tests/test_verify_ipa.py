"""Generated archive and profile inputs for the local IPA gate."""

from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import stat
import sys
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify_ipa", root / "ops/verify-ipa.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)

SOURCE = {
    "bundle_id": verify.BUNDLE_ID,
    "marketing_version": "0.2.14",
    "build_number": "4",
    "minimum_ios": "17.0",
    "usage_descriptions": ["NSLocalNetworkUsageDescription", "NSMicrophoneUsageDescription"],
}
METADATA = {
    "CFBundleIdentifier": verify.BUNDLE_ID,
    "CFBundleShortVersionString": SOURCE["marketing_version"],
    "CFBundleVersion": SOURCE["build_number"],
    "MinimumOSVersion": "17.0",
    "CFBundleExecutable": "RUWAC",
    "CFBundlePackageType": "APPL",
    "CFBundleSupportedPlatforms": ["iPhoneOS"],
    "UIDeviceFamily": [1, 2],
    "DTSDKName": "iphoneos26.5",
    "DTXcode": "2650",
    **{key: "Generated permission text" for key in SOURCE["usage_descriptions"]},
}


VPN_PREFIX = "LEGACY1234"
VPN_GROUP = f"{VPN_PREFIX}.{verify.VPN_KEYCHAIN_SUFFIX}"
TUNNEL_SOURCE = {**SOURCE, "vpn_bundle_id": verify.TUNNEL_ID}
TUNNEL_METADATA = {
    **METADATA,
    "CFBundleIdentifier": verify.TUNNEL_ID,
    "CFBundleExecutable": verify.TUNNEL_TARGET,
    "CFBundlePackageType": "XPC!",
    "NSExtension": {
        "NSExtensionPointIdentifier": "com.apple.networkextension.packet-tunnel",
        "NSExtensionPrincipalClass": f"{verify.TUNNEL_TARGET}.PacketTunnelProvider",
    },
    "RUWACVPNKeychainGroup": VPN_GROUP,
}


class IPATests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.directory = Path(work.name)
        self.ipa = self.directory / "RUWAC.ipa"

    def make_ipa(self, overrides=None, extra=(), omit_profile=False):
        with zipfile.ZipFile(self.ipa, "w") as zip_file:
            zip_file.writestr(f"{verify.APP}/Info.plist", plistlib.dumps({**METADATA, **(overrides or {})}))
            zip_file.writestr(f"{verify.APP}/RUWAC", b"fixture executable")
            if not omit_profile:
                zip_file.writestr(f"{verify.APP}/embedded.mobileprovision", b"fixture profile")
            for member in extra:
                is_directory = member.is_dir() if isinstance(member, zipfile.ZipInfo) else member.endswith("/")
                zip_file.writestr(member, b"" if is_directory else b"fixture member")

    def make_vpn_ipa(self, overrides=None, omit_profile=False):
        self.make_ipa({"RUWACVPNKeychainGroup": VPN_GROUP})
        tunnel = f"{verify.APP}/{verify.TUNNEL_BUNDLE}"
        with zipfile.ZipFile(self.ipa, "a") as archive:
            archive.writestr(f"{tunnel}/Info.plist", plistlib.dumps({**TUNNEL_METADATA, **(overrides or {})}))
            archive.writestr(f"{tunnel}/{verify.TUNNEL_TARGET}", b"fixture tunnel executable")
            if not omit_profile:
                archive.writestr(f"{tunnel}/embedded.mobileprovision", b"fixture tunnel profile")

    def test_metadata_rejects_missing_unexpected_or_wrong_packet_tunnel(self):
        self.make_ipa()
        with self.assertRaisesRegex(verify.Rejected, "packet tunnel presence"):
            verify.inspect_metadata(self.ipa, TUNNEL_SOURCE, 26)
        self.make_vpn_ipa()
        with self.assertRaisesRegex(verify.Rejected, "packet tunnel presence"):
            verify.inspect_metadata(self.ipa, SOURCE, 26)
        self.assertEqual(verify.inspect_metadata(self.ipa, TUNNEL_SOURCE, 26)["vpn_keychain_group"], VPN_GROUP)
        for changes, label in (
            ({"CFBundleVersion": "1"}, "CFBundleVersion"),
            ({"CFBundleShortVersionString": "1.0"}, "CFBundleShortVersionString"),
            ({"CFBundleIdentifier": "com.example.other"}, "bundle identity"),
            ({"CFBundleSupportedPlatforms": ["iPhoneSimulator"]}, "device build"),
            ({"RUWACVPNKeychainGroup": "WRONGG1234.other"}, "same VPN Keychain group"),
            ({"NSExtension": {}}, "extension point or provider class"),
        ):
            with self.subTest(changes=changes), self.assertRaisesRegex(verify.Rejected, label):
                self.make_vpn_ipa(changes)
                verify.inspect_metadata(self.ipa, TUNNEL_SOURCE, 26)
        self.make_vpn_ipa(omit_profile=True)
        with self.assertRaises(KeyError):
            verify.inspect_metadata(self.ipa, TUNNEL_SOURCE, 26)

    def test_vpn_profiles_bind_the_packet_tunnel_and_limit_its_keychain_access(self):
        app_id = f"{VPN_PREFIX}.{verify.BUNDLE_ID}"
        app = {
            "application-identifier": app_id,
            "keychain-access-groups": [app_id, VPN_GROUP],
            verify.VPN_CAPABILITY: [verify.PACKET_TUNNEL],
        }
        tunnel = {
            **app,
            "application-identifier": f"{VPN_PREFIX}.{verify.TUNNEL_ID}",
            "keychain-access-groups": [VPN_GROUP],
        }
        app_profile = {**app, "keychain-access-groups": [f"{VPN_PREFIX}.*"]}
        verify.verify_vpn_entitlements(app, app_profile, tunnel, tunnel, VPN_GROUP)
        for changes, target, label in (
            ({"application-identifier": f"OTHERP1234.{verify.TUNNEL_ID}"}, "tunnel", "signing prefix"),
            ({"keychain-access-groups": [app_id, VPN_GROUP]}, "tunnel", "limit the tunnel"),
            ({verify.VPN_CAPABILITY: []}, "tunnel", "authorize the packet tunnel entitlement"),
            ({verify.VPN_CAPABILITY: []}, "tunnel_profile", "authorize the packet tunnel entitlement"),
            ({"keychain-access-groups": [app_id]}, "app_profile", "authorize the signed VPN Keychain groups"),
            ({"keychain-access-groups": [VPN_GROUP]}, "app_profile", "authorize the signed VPN Keychain groups"),
        ):
            fields = dict(app=app, app_profile=app_profile, tunnel=tunnel, tunnel_profile=tunnel)
            fields[target] = {**fields[target], **changes}
            with self.subTest(changes=changes, target=target), self.assertRaisesRegex(verify.Rejected, label):
                verify.verify_vpn_entitlements(**fields, group=VPN_GROUP)

    def test_metadata_checks_both_families_and_the_device_sdk(self):
        self.make_ipa()
        info = verify.inspect_metadata(self.ipa, SOURCE, 26)
        self.assertEqual(info["UIDeviceFamily"], [1, 2])
        self.assertEqual(info["DTSDKName"], "iphoneos26.5")
        for changes, label in (
            ({"CFBundleIdentifier": "com.example.other"}, "bundle ID"),
            ({"CFBundleVersion": "3"}, "build number"),
            ({"CFBundleShortVersionString": "0.2.15"}, "marketing version"),
            ({"MinimumOSVersion": "18.0"}, "deployment target"),
            ({"CFBundleSupportedPlatforms": ["iPhoneSimulator"]}, "device build"),
            ({"UIDeviceFamily": [1]}, "iPhone and iPad"),
            ({"UIDeviceFamily": [True, 2]}, "iPhone and iPad"),
            ({"UIDeviceFamily": [1, 2.0]}, "iPhone and iPad"),
            ({"DTSDKName": "iphoneos25.5"}, "device SDK"),
            ({"DTXcode": "2500"}, "Xcode version"),
            ({"NSMicrophoneUsageDescription": ""}, "permission text"),
        ):
            with self.subTest(changes=changes), self.assertRaisesRegex(verify.Rejected, label):
                self.make_ipa(changes)
                verify.inspect_metadata(self.ipa, SOURCE, 26)

    def test_rejects_unsafe_zip_members_and_missing_profile(self):
        symlink = zipfile.ZipInfo(f"{verify.APP}/link")
        symlink.create_system = 3
        symlink.external_attr = (stat.S_IFLNK | 0o777) << 16
        for member, label in (
            ("../outside", "unsafe archive path"),
            (f"{verify.APP}/info.plist", "duplicate archive paths"),
            (symlink, "symlink or special file"),
            ("Payload/Other.app/Info.plist", "exactly Payload/RUWAC.app"),
            ("Payload/Other.APP/Info.plist", "exactly Payload/RUWAC.app"),
        ):
            with self.subTest(member=member), self.assertRaisesRegex(verify.Rejected, label):
                self.make_ipa(extra=[member])
                verify.inspect_metadata(self.ipa, SOURCE, 26)
        self.make_ipa(omit_profile=True)
        with self.assertRaises(KeyError):
            verify.inspect_metadata(self.ipa, SOURCE, 26)

    def test_rejects_implicit_and_explicit_directory_collisions(self):
        conflicting_kind = zipfile.ZipInfo(f"{verify.APP}/IncorrectKind/")
        conflicting_kind.create_system = 3
        conflicting_kind.external_attr = (stat.S_IFREG | 0o644) << 16
        for members, label in (
            (["Resources/one", "resources/two"], "colliding directory spellings"),
            (["Café/one", "Cafe\u0301/two"], "colliding directory spellings"),
            (["Assets/", "assets/item"], "colliding directory spellings"),
            (["Node", "node/child"], "collides with a parent directory"),
            (["Empty//"], "unsafe archive path"),
            ([conflicting_kind], "member type disagrees"),
        ):
            extras = [f"{verify.APP}/{member}" if isinstance(member, str) else member for member in members]
            with self.subTest(members=extras), self.assertRaisesRegex(verify.Rejected, label):
                self.make_ipa(extra=extras)
                verify.inspect_metadata(self.ipa, SOURCE, 26)
        self.make_ipa(extra=[f"{verify.APP}/Assets/file", f"{verify.APP}/Assets/"])
        self.assertEqual(verify.inspect_metadata(self.ipa, SOURCE, 26)["UIDeviceFamily"], [1, 2])

    def test_device_build_version_is_checked_for_each_slice(self):
        def inspect(second):
            def apple_tool(*args):
                if args == ("/usr/bin/lipo", "-archs", "RUWAC"):
                    return b"arm64 arm64e", b""
                self.assertEqual(args[:3], ("/usr/bin/xcrun", "vtool", "-arch"))
                self.assertEqual(args[4:], ("-show-build", "RUWAC"))
                output = first if args[3] == "arm64" else second
                return output.encode(), b""
            with patch.object(verify, "command", side_effect=apple_tool):
                return verify.verify_device_executable(Path("RUWAC"), "17.0", "iphoneos26.5")

        first = "Load command 9\n      cmd LC_BUILD_VERSION\n platform IOS\n    minos 17.0\n      sdk 26.5\n"
        receipt = inspect(first.replace("17.0", "17").replace("26.5", "26.5.0"))
        self.assertEqual(receipt["architecture_slices"], ["arm64", "arm64e"])
        self.assertEqual(receipt["executable_build_versions"]["arm64e"], {"minos": "17", "sdk": "26.5.0"})
        for output, label in ((first.replace("17.0", "18.0"), "minos"),
                              (first.replace("26.5", "25.5"), "sdk"),
                              (first.replace(" IOS", " IOSSIMULATOR"), "platform"),
                              (first.replace("minos 17.0", "minos unknown"), "minos"),
                              (first.replace("sdk 26.5", ""), "sdk"),
                              (first + "   sdk 26.5\n", "sdk")):
            with self.subTest(output=output), self.assertRaisesRegex(verify.Rejected, "arm64e.*" + label):
                inspect(output)

    def test_signed_identity_requires_a_current_store_profile(self):
        team = "ABCD123456"
        entitlements = {
            "application-identifier": f"LEGACY1234.{verify.BUNDLE_ID}",
            "com.apple.developer.team-identifier": team,
            "get-task-allow": False,
        }
        now = datetime(2026, 11, 30, tzinfo=timezone.utc)
        profile = {
            "Entitlements": entitlements.copy(),
            "TeamIdentifier": [team],
            "ApplicationIdentifierPrefix": ["LEGACY1234"],
            "DeveloperCertificates": [b"generated certificate"],
            "ExpirationDate": (now + timedelta(days=1)).replace(tzinfo=None),
        }
        self.assertEqual(verify.verify_profile(profile, entitlements, b"generated certificate", team, now), "2026-12-01")
        for changes, label in (
            ({"ExpirationDate": now - timedelta(days=1)}, "expired"),
            ({"DeveloperCertificates": [b"different certificate"]}, "certificate"),
            ({"TeamIdentifier": ["ZZZZ123456"]}, "signing team"),
            ({"ApplicationIdentifierPrefix": ["ZZZZ123456"]}, "application identifier"),
            ({"ProvisionedDevices": []}, "lists devices"),
            ({"ProvisionsAllDevices": True}, "enterprise"),
        ):
            with self.subTest(changes=changes), self.assertRaisesRegex(verify.Rejected, label):
                verify.verify_profile({**profile, **changes}, entitlements, b"generated certificate", team, now)
        with self.assertRaisesRegex(verify.Rejected, "debugger attachment"):
            verify.verify_profile(profile, {**entitlements, "get-task-allow": True}, b"generated certificate", team, now)

    def test_public_tag_conflict_uses_the_peeled_commit(self):
        tag = "v0.2.14i2"
        ref = "refs/tags/" + tag
        source = {"tag": tag, "source_commit": "a" * 40}
        expected_command = ("ls-remote", "--tags", verify.RELEASE_REPOSITORY, ref, ref + "^{}")
        annotated = f"{'b' * 40}\t{ref}\n{'a' * 40}\t{ref}^{{}}\n".encode()
        for response, expected in ((b"", None), (annotated, "a" * 40),
                                   (f"{'a' * 40}\t{ref}\n".encode(), "a" * 40)):
            with self.subTest(response=response), patch.object(verify, "git", return_value=response) as fetch:
                self.assertEqual(verify.public_release_ref(source)["public_release_ref"], expected)
                fetch.assert_called_once_with(*expected_command)
        with patch.object(verify, "git", return_value=annotated):
            with self.assertRaisesRegex(verify.Rejected, "different source commit"):
                verify.public_release_ref({"tag": tag, "source_commit": "b" * 40})

    def make_tagged_project(self, shared_settings=False, vpn=False):
        project = (
            "options:\n"
            "  deploymentTarget:\n"
            "    iOS: '17.0'\n"
            "targets:\n"
            "  RUWAC:\n"
            "    settings:\n"
            "      base:\n"
            "        INFOPLIST_KEY_NSMicrophoneUsageDescription: Generated text\n"
            f"        PRODUCT_BUNDLE_IDENTIFIER: {verify.BUNDLE_ID}\n"
            f"        MARKETING_VERSION: {SOURCE['marketing_version']}\n"
            f"        CURRENT_PROJECT_VERSION: '{SOURCE['build_number']}'\n"
        )
        if shared_settings:
            lines = project.splitlines(keepends=True)
            version_lines = [line for line in lines if line.lstrip().startswith(
                ("MARKETING_VERSION:", "CURRENT_PROJECT_VERSION:"))]
            project = "settings:\n  base:\n" + "".join(line[4:] for line in version_lines)
            project += "".join(line for line in lines if line not in version_lines)
        if vpn:
            project += f"  {verify.TUNNEL_TARGET}:\n    settings:\n      base:\n"
            project += f"        PRODUCT_BUNDLE_IDENTIFIER: {verify.TUNNEL_ID}\n"
        (self.directory / "project.yml").write_text(project)
        (self.directory / "Package.resolved").write_text("generated lock")
        def git(*arguments):
            return subprocess.check_output(["git", "-C", str(self.directory), *arguments], stderr=subprocess.DEVNULL).decode().strip()
        git("init")
        git("add", "project.yml", "Package.resolved")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-m", "Generated candidate")
        commit = git("rev-parse", "HEAD")
        for slot in (1, 2, 3, 4, 8, 10):
            git("tag", f"v0.2.14i{slot}")
        return commit

    def test_project_wide_version_settings_match_the_ios_tag(self):
        commit = self.make_tagged_project(shared_settings=True, vpn=True)
        with patch.object(verify, "ROOT", self.directory):
            projection = verify.source_projection("v0.2.14i2", commit, 3)
        self.assertEqual(projection["marketing_version"], SOURCE["marketing_version"])
        self.assertEqual(projection["build_number"], SOURCE["build_number"])
        self.assertEqual(projection["vpn_bundle_id"], verify.TUNNEL_ID)

    def test_metadata_command_emits_a_receipt_only_for_a_matching_export(self):
        commit = self.make_tagged_project()
        script = self.directory / "ops/verify-ipa.py"
        script.parent.mkdir()
        shutil.copyfile(verify.__file__, script)
        self.make_ipa()
        arguments = [sys.executable, "-B", str(script), "--metadata-only", str(self.ipa),
                     "--tag", "v0.2.14i2", "--source-commit", commit, "--previous-build", "3"]
        receipt = json.loads(subprocess.check_output(arguments))
        self.assertEqual(receipt["source_commit"], commit)
        self.assertEqual(receipt["ipa_sha256"], hashlib.sha256(self.ipa.read_bytes()).hexdigest())
        self.assertEqual(receipt["ipa_bytes"], self.ipa.stat().st_size)
        self.assertEqual(receipt["scope"], "metadata-only")
        self.assertEqual(receipt["signature"], "not checked")
        self.make_ipa({"UIDeviceFamily": [True, 2]})
        rejected = subprocess.run(arguments, capture_output=True, text=True)
        self.assertEqual(rejected.returncode, 1)
        self.assertEqual(rejected.stdout, "")
        self.assertIn("iPhone and iPad", rejected.stderr)

    def test_tag_projection_binds_commit_lock_and_build_floor(self):
        commit = self.make_tagged_project()
        def git(*arguments):
            return subprocess.check_output(["git", "-C", str(self.directory), *arguments]).decode().strip()
        with patch.object(verify, "ROOT", self.directory):
            for slot in (1, 2, 3, 4, 8, 10):
                projection = verify.source_projection(f"v0.2.14i{slot}", commit, 3)
                self.assertEqual(projection["usage_descriptions"], SOURCE["usage_descriptions"])
                self.assertEqual(projection["source_tree"], git("rev-parse", "HEAD^{tree}"))
                self.assertEqual(projection["build_number"], "4")
                self.assertEqual(projection["swift_package_lock_sha256"], verify.sha256(self.directory / "Package.resolved"))
            with self.assertRaisesRegex(verify.Rejected, "approved iOS iteration"):
                verify.source_projection("v0.2.14i0", commit, 3)
            with self.assertRaisesRegex(verify.Rejected, "supplied commit"):
                verify.source_projection("v0.2.14i4", "0" * 40, 3)
            with self.assertRaisesRegex(verify.Rejected, "exceed"):
                verify.source_projection("v0.2.14i4", commit, 4)


if __name__ == "__main__":
    unittest.main()

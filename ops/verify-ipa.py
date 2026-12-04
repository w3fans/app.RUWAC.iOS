#!/usr/bin/env python3
"""Verify a locally exported RUWAC IPA and emit a receipt for release handoff."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "com.pzb.ruwac.ios"
TUNNEL_TARGET = "RUWACVPNTunnel"
TUNNEL_BUNDLE = f"PlugIns/{TUNNEL_TARGET}.appex"
TUNNEL_ID = f"{BUNDLE_ID}.vpn"
VPN_KEYCHAIN_SUFFIX = f"{BUNDLE_ID}.vpn-profile"
VPN_CAPABILITY = "com.apple.developer.networking.networkextension"
PACKET_TUNNEL = "packet-tunnel-provider"
RELEASE_REPOSITORY = "https://github.com/w3fans/app.RUWAC.iOS.git"
APP = "Payload/RUWAC.app"
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
TAG_PATTERN = rf"v({VERSION})i[1-9][0-9]*"
USAGE_KEYS = (
    "NSLocalNetworkUsageDescription",
)


class Rejected(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Rejected(message)


def command(*arguments, cwd=None):
    try:
        result = subprocess.run(arguments, cwd=cwd, capture_output=True, timeout=180, check=True)
    except (OSError, subprocess.SubprocessError) as error:
        raise Rejected(f"{Path(arguments[0]).name} could not verify the candidate.") from error
    return result.stdout, result.stderr


def git(*arguments):
    return command("git", "-C", str(ROOT), *arguments)[0]


def source_projection(tag, expected_commit, previous_build):
    match = re.fullmatch(TAG_PATTERN, tag)
    require(match is not None, "Use an approved iOS iteration tag from the release controller.")
    require(re.fullmatch(r"[0-9a-f]{40}", expected_commit) is not None, "Use the full approved source commit.")
    commit = git("rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}").decode().strip()
    require(commit == expected_commit, "The approved tag does not point to the supplied commit.")
    project = git("show", f"{commit}:project.yml").decode()

    def setting(name, pattern, indentation=r" {8}"):
        values = re.findall(rf"(?m)^{indentation}{name}: ['\"]?({pattern})['\"]?[ \t]*$", project)
        require(len(values) == 1, f"The tagged project must define one {name}.")
        return values[0]

    bundle = setting("PRODUCT_BUNDLE_IDENTIFIER", re.escape(BUNDLE_ID))
    version = setting("MARKETING_VERSION", VERSION, r"(?: {4}| {8})")
    build = setting("CURRENT_PROJECT_VERSION", r"[1-9][0-9]*", r"(?: {4}| {8})")
    vpn_bundle_id = (setting("PRODUCT_BUNDLE_IDENTIFIER", re.escape(TUNNEL_ID))
                     if re.search(rf"(?m)^  {TUNNEL_TARGET}:[ \t]*$", project) else None)
    require(version == match[1], "The tag core disagrees with the Apple marketing version.")
    require(int(build) > previous_build, "The tagged build must exceed the previous App Store Connect build.")
    deployment = re.findall(r"(?m)^  deploymentTarget:[ \t]*\n    iOS: ['\"]?([0-9]+(?:\.[0-9]+){1,2})['\"]?[ \t]*$", project)
    require(len(deployment) == 1, "The tagged project must define an iOS deployment target.")
    lock = git("show", f"{commit}:Package.resolved")
    return {
        "tag": tag,
        "source_commit": commit,
        "source_tree": git("rev-parse", f"{commit}^{{tree}}").decode().strip(),
        "swift_package_lock_sha256": hashlib.sha256(lock).hexdigest(),
        "bundle_id": bundle,
        **({"vpn_bundle_id": vpn_bundle_id} if vpn_bundle_id else {}),
        "marketing_version": version,
        "build_number": build,
        "minimum_ios": deployment[0],
        "usage_descriptions": sorted(set(USAGE_KEYS) | set(re.findall(
            r"(?m)^        INFOPLIST_KEY_(NS\w+UsageDescription):", project
        ))),
        "previous_app_store_build": previous_build,
    }


def public_release_ref(source):
    ref = f"refs/tags/{source['tag']}"
    raw = git("ls-remote", "--tags", RELEASE_REPOSITORY, ref, ref + "^{}")
    refs = {name: commit for commit, name in (row.split("\t", 1) for row in raw.decode().splitlines())}
    public_commit = refs.get(ref + "^{}", refs.get(ref))
    require(public_commit is None or public_commit == source["source_commit"],
            f"The public release tag {source['tag']} points to a different source commit ({public_commit}).")
    return {"public_release_ref": public_commit, "release_repository": RELEASE_REPOSITORY}


def verify_entry_names(archive):
    entries = {}
    top_apps = set()
    total_bytes = 0
    for entry in archive.infolist():
        name = entry.filename.rstrip("/")
        parts = name.split("/")
        require(entry.orig_filename == entry.filename and "\\" not in name and not entry.filename.endswith("//")
                and all(part not in {"", ".", ".."} for part in parts), "The IPA contains an unsafe archive path.")
        key = unicodedata.normalize("NFC", name).casefold()
        require(key not in entries, "The IPA contains duplicate archive paths.")
        is_directory = entry.is_dir()
        kind = stat.S_IFMT(entry.external_attr >> 16)
        require(kind in (0, stat.S_IFREG, stat.S_IFDIR), "The IPA contains a symlink or special file.")
        require(kind in (0, stat.S_IFDIR if is_directory else stat.S_IFREG),
                "The IPA archive member type disagrees with its path.")
        entries[key] = (name, is_directory)
        total_bytes += entry.file_size
        require(total_bytes <= 1024**3, "The IPA exceeds the inspection size limit.")
        if len(parts) >= 2 and parts[0] == "Payload" and parts[1].casefold().endswith(".app"):
            top_apps.add("/".join(parts[:2]))
    directories = {key: name for key, (name, is_directory) in entries.items() if is_directory}
    for name, _ in entries.values():
        for parent in PurePosixPath(name).parents:
            spelling = parent.as_posix()
            key = unicodedata.normalize("NFC", spelling).casefold()
            require(key not in entries or entries[key][1], "An IPA file collides with a parent directory.")
            require(directories.setdefault(key, spelling) == spelling, "The IPA contains colliding directory spellings.")
    require(top_apps == {APP}, "Expected exactly Payload/RUWAC.app.")


def inspect_packet_tunnel(archive, source, app):
    path = f"{APP}/{TUNNEL_BUNDLE}"
    expected = source.get("vpn_bundle_id")
    present = any(name.casefold().rstrip("/") == path.casefold()
                  or name.casefold().startswith(path.casefold() + "/") for name in archive.namelist())
    require(present == bool(expected), "The IPA packet tunnel presence disagrees with source.")
    if not present:
        return {}
    info = archive.getinfo(f"{path}/Info.plist")
    require(0 < info.file_size <= 1024**2, "The packet tunnel Info.plist exceeds the inspection limit.")
    tunnel = plistlib.loads(archive.read(info))
    require(isinstance(tunnel, dict) and tunnel.get("CFBundleIdentifier") == expected
            and tunnel.get("CFBundleExecutable") == TUNNEL_TARGET and tunnel.get("CFBundlePackageType") == "XPC!",
            "The packet tunnel bundle identity disagrees with source.")
    for key in ("CFBundleVersion", "CFBundleShortVersionString", "MinimumOSVersion", "DTSDKName"):
        require(tunnel.get(key) == app[key], f"The packet tunnel {key} disagrees with the app.")
    require(tunnel.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "The packet tunnel is not a device build.")
    extension = tunnel.get("NSExtension")
    require(isinstance(extension, dict)
            and extension.get("NSExtensionPointIdentifier") == "com.apple.networkextension.packet-tunnel"
            and extension.get("NSExtensionPrincipalClass") == f"{TUNNEL_TARGET}.PacketTunnelProvider",
            "The packet tunnel extension point or provider class is invalid.")
    group = app.get("RUWACVPNKeychainGroup")
    require(isinstance(group, str) and group == tunnel.get("RUWACVPNKeychainGroup")
            and re.fullmatch(rf"[A-Z0-9]{{10}}\.{re.escape(VPN_KEYCHAIN_SUFFIX)}", group),
            "The app and packet tunnel must declare the same VPN Keychain group.")
    require(archive.getinfo(f"{path}/{TUNNEL_TARGET}").file_size > 0, "The packet tunnel executable is empty.")
    require(archive.getinfo(f"{path}/embedded.mobileprovision").file_size > 0,
            "The packet tunnel has no embedded profile.")
    return {"vpn_keychain_group": group}


def inspect_metadata(ipa, source, minimum_sdk):
    with zipfile.ZipFile(ipa) as archive:
        verify_entry_names(archive)
        info = archive.getinfo(f"{APP}/Info.plist")
        require(0 < info.file_size <= 1024**2, "The app Info.plist exceeds the inspection limit.")
        metadata = plistlib.loads(archive.read(info))
        require(isinstance(metadata, dict), "Invalid app Info.plist.")
        require(metadata.get("CFBundleIdentifier") == source["bundle_id"], "The IPA bundle ID disagrees with source.")
        require(metadata.get("CFBundleShortVersionString") == source["marketing_version"], "The IPA marketing version disagrees with source.")
        require(metadata.get("CFBundleVersion") == source["build_number"], "The IPA build number disagrees with source.")
        require(metadata.get("MinimumOSVersion") == source["minimum_ios"], "The IPA deployment target disagrees with source.")
        require(metadata.get("CFBundleExecutable") == "RUWAC" and metadata.get("CFBundlePackageType") == "APPL",
                "The IPA does not identify the expected app executable.")
        require(archive.getinfo(f"{APP}/RUWAC").file_size > 0, "The IPA executable is empty.")
        require(archive.getinfo(f"{APP}/embedded.mobileprovision").file_size > 0, "The IPA has no embedded profile.")
        families = metadata.get("UIDeviceFamily")
        require(isinstance(families, list) and all(type(value) is int for value in families)
                and sorted(families) == [1, 2], "The IPA must support iPhone and iPad.")
        require(metadata.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "The IPA is not a device build.")
        sdk = re.fullmatch(r"iphoneos([0-9]+)(?:\.[0-9]+){0,2}", str(metadata.get("DTSDKName", "")))
        require(sdk is not None and int(sdk[1]) >= minimum_sdk, "The device SDK is below the requested minimum.")
        xcode = str(metadata.get("DTXcode", ""))
        require(re.fullmatch(r"[0-9]{4,5}", xcode) and int(xcode) >= minimum_sdk * 100, "The Xcode version is below the requested minimum.")
        require(all(isinstance(metadata.get(key), str) and metadata[key].strip() for key in source["usage_descriptions"]),
                "The IPA is missing required permission text.")
        result = {key: metadata[key] for key in ("UIDeviceFamily", "DTSDKName", "DTXcode")}
        result.update(inspect_packet_tunnel(archive, source, metadata))
        return result


def verify_profile(profile, entitlements, leaf_certificate, expected_team, now, bundle_id=BUNDLE_ID):
    require(isinstance(profile, dict) and isinstance(entitlements, dict), "Invalid signing metadata.")
    allowed = profile.get("Entitlements")
    require(isinstance(allowed, dict), "The profile does not contain an entitlement allowlist.")
    ends_at = profile.get("ExpirationDate")
    require(isinstance(ends_at, datetime), "The profile has no expiration.")
    if ends_at.tzinfo is None:
        ends_at = ends_at.replace(tzinfo=timezone.utc)
    require(ends_at > now, "The provisioning profile has expired.")
    require("ProvisionedDevices" not in profile and not profile.get("ProvisionsAllDevices"),
            "The provisioning profile lists devices or is an enterprise profile.")
    teams = profile.get("TeamIdentifier", [])
    team_key = "com.apple.developer.team-identifier"
    require(isinstance(teams, list) and expected_team in teams and allowed.get(team_key) == expected_team
            and entitlements.get(team_key) == expected_team, "The profile and app do not match the expected signing team.")
    application = entitlements.get("application-identifier")
    prefixes = profile.get("ApplicationIdentifierPrefix", [])
    require(isinstance(prefixes, list) and application == allowed.get("application-identifier")
            and application in [f"{prefix}.{bundle_id}" for prefix in prefixes], "The profile and app do not match the explicit application identifier.")
    require(not allowed.get("get-task-allow") and not entitlements.get("get-task-allow"),
            "The profile or app permits debugger attachment.")
    certificates = profile.get("DeveloperCertificates")
    require(isinstance(certificates, list) and leaf_certificate in certificates, "The signature certificate does not match the profile.")
    return ends_at.date().isoformat()


def verify_device_executable(executable, minimum_ios, sdk_name):
    slices = sorted(set(command("/usr/bin/lipo", "-archs", str(executable))[0].decode().split()))
    require("arm64" in slices and set(slices) <= {"arm64", "arm64e"}, "Unexpected device executable slices.")

    def version(value):
        parts = tuple(map(int, value.split(".")))
        return parts + (0,) * (3 - len(parts))

    builds = {}
    for arch in slices:
        output = command("/usr/bin/xcrun", "vtool", "-arch", arch, "-show-build", str(executable))[0].decode()
        platforms = re.findall(r"(?m)^[ \t]*platform[ \t]+(\S+)[ \t]*$", output)
        require(platforms == ["IOS"], f"The {arch} executable does not target the iOS device platform.")
        details = {}
        for field, expected in (("minos", minimum_ios), ("sdk", sdk_name.removeprefix("iphoneos"))):
            values = re.findall(rf"(?m)^[ \t]*{field}[ \t]+(\S+)[ \t]*$", output)
            require(len(values) == 1 and re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", values[0])
                    and version(values[0]) == version(expected),
                    f"The {arch} executable {field} disagrees with the app metadata.")
            details[field] = values[0]
        builds[arch] = details
    return {"architecture_slices": slices, "executable_build_versions": builds}


def verify_signed_bundle(bundle, certificate, expected_team, now, bundle_id):
    _, signing = command("/usr/bin/codesign", "--display", "--verbose=4", str(bundle))
    require(re.search(rb"(?m)^Authority=(?:Apple Distribution|iPhone Distribution):", signing),
            f"{bundle_id} has no Apple distribution identity.")
    command("/usr/bin/codesign", "--display", f"--extract-certificates={certificate}", str(bundle))
    entitlements = plistlib.loads(command(
        "/usr/bin/codesign", "--display", "--entitlements", "-", "--xml", str(bundle))[0])
    profile = plistlib.loads(command("/usr/bin/security", "cms", "-D", "-i", str(bundle / "embedded.mobileprovision"))[0])
    expiration = verify_profile(profile, entitlements, Path(f"{certificate}0").read_bytes(),
                                expected_team, now, bundle_id)
    return expiration, entitlements, profile["Entitlements"]


def verify_vpn_entitlements(app, app_profile, tunnel, tunnel_profile, group):
    app_id = app["application-identifier"]
    prefix = app_id.removesuffix("." + BUNDLE_ID)
    require(group == f"{prefix}.{VPN_KEYCHAIN_SUFFIX}"
            and tunnel["application-identifier"] == f"{prefix}.{TUNNEL_ID}",
            "The app and packet tunnel do not share the expected signing prefix.")
    require(app.get("keychain-access-groups") == [app_id, group]
            and tunnel.get("keychain-access-groups") == [group],
            "VPN Keychain access must preserve app credentials and limit the tunnel to the shared VPN group.")
    for signed, allowed in ((app, app_profile), (tunnel, tunnel_profile)):
        allowed_capabilities = allowed.get(VPN_CAPABILITY)
        require(signed.get(VPN_CAPABILITY) == [PACKET_TUNNEL]
                and isinstance(allowed_capabilities, list) and PACKET_TUNNEL in allowed_capabilities,
                "The app and tunnel signatures and profiles must authorize the packet tunnel entitlement.")
        groups = allowed.get("keychain-access-groups")
        require(isinstance(groups, list) and all(
            item in groups or f"{prefix}.*" in groups for item in signed["keychain-access-groups"]),
            "A provisioning profile does not authorize the signed VPN Keychain groups.")


def verify_apple_signing(ipa, expected_team, minimum_ios, sdk_name, vpn_group=None):
    require(sys.platform == "darwin", "Signed IPA verification requires macOS and Xcode.")
    with tempfile.TemporaryDirectory(prefix=".verify-ipa-", dir=ipa.parent) as work:
        temporary = Path(work)
        command("/usr/bin/ditto", "-x", "-k", str(ipa), str(temporary))
        app = temporary / APP
        now = datetime.now(timezone.utc)
        builds = verify_device_executable(app / "RUWAC", minimum_ios, sdk_name)
        command("/usr/bin/codesign", "--verify", "--deep", "--strict", "--test-requirement", "=anchor apple generic", str(app))
        expiration, app_signed, app_allowed = verify_signed_bundle(
            app, temporary / "certificate", expected_team, now, BUNDLE_ID)
        result = {**builds, "profile_expiration": expiration, "signature": "verified"}
        if vpn_group:
            tunnel = app / TUNNEL_BUNDLE
            command("/usr/bin/codesign", "--verify", "--strict", "--test-requirement",
                    "=anchor apple generic", str(tunnel))
            tunnel_builds = verify_device_executable(tunnel / TUNNEL_TARGET, minimum_ios, sdk_name)
            tunnel_expiration, tunnel_signed, tunnel_allowed = verify_signed_bundle(
                tunnel, temporary / "tunnel-certificate", expected_team, now, TUNNEL_ID)
            verify_vpn_entitlements(app_signed, app_allowed, tunnel_signed, tunnel_allowed, vpn_group)
            result["vpn_extension_signing"] = {**tunnel_builds, "profile_expiration": tunnel_expiration}
        return result


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path, nargs="?")
    parser.add_argument("--tag", required=True)
    parser.add_argument("--source-commit", required=True)
    parser.add_argument("--previous-build", required=True, type=int)
    parser.add_argument("--minimum-sdk", type=int, default=26)
    parser.add_argument("--team-id")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--metadata-only", action="store_true", help="Inspect IPA metadata without verifying Apple signing")
    mode.add_argument("--source-only", action="store_true", help="Check the approved local tag and public release identity without an IPA")
    args = parser.parse_args()
    try:
        require(args.previous_build >= 0 and args.minimum_sdk >= 26, "Invalid previous build or minimum device SDK.")
        require(args.source_only == (args.ipa is None), "Supply an exported IPA or select --source-only.")
        require(args.metadata_only or args.source_only or re.fullmatch(r"[A-Z0-9]{10}", args.team_id or ""),
                "Provide the expected Apple team ID for signed verification.")
        source = source_projection(args.tag, args.source_commit, args.previous_build)
        if not args.metadata_only:
            source.update(public_release_ref(source))
        if args.source_only:
            print(json.dumps({"schema": 1, **source, "scope": "source-only",
                              "signature": "not checked", "app_store_connect": "not checked"}, indent=2))
            return 0
        ipa = args.ipa.resolve(strict=True)
        require(ipa.is_file() and ipa.suffix.lower() == ".ipa", "Provide an exported .ipa file.")
        digest = sha256(ipa)
        metadata = inspect_metadata(ipa, source, args.minimum_sdk)
        signing = {"signature": "not checked"} if args.metadata_only else verify_apple_signing(
            ipa, args.team_id, source["minimum_ios"], metadata["DTSDKName"], metadata.get("vpn_keychain_group"))
        require(digest == sha256(ipa), "The IPA changed during verification.")
        print(json.dumps({
            "schema": 1, "ipa_sha256": digest, "ipa_bytes": ipa.stat().st_size,
            **source, **metadata, **signing,
            "scope": "metadata-only" if args.metadata_only else "local signed-IPA verification",
            "app_store_connect": "not checked",
        }, indent=2))
    except (Rejected, OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException, zipfile.BadZipFile) as error:
        # Apple tool output and signing material belong only on the authorized runner.
        print(f"IPA verification failed: {error}" if isinstance(error, Rejected) else "IPA verification failed: invalid or unreadable input.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

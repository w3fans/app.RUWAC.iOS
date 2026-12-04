"""Run the reviewed Debian or Fedora package flow on a disposable GitHub-hosted Linux runner."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from uuid import uuid4

from check_real_paste import check as verify_pty

SCRIPT = Path(__file__).resolve().parents[1] / "RUWAC/Resources/remote-ruwac-packages.py"
OLD_URL = "https://github.com/w3fans/RUWAC/releases/download/v0.4.96/ruwac_0.4.96-1_amd64.deb"
OLD_SHA256 = "4298aa45c422f10c6e9fdd7594a9b5e4bb62c24470a4a375e9a4c2fa633aeb3f"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def request(operation, review=None, *, platform="debian"):
    identifier = str(uuid4())
    payload = {"id": identifier, "operation": operation}
    if review is not None:
        payload[platform] = review
    helper = [sys.executable, "-B", str(SCRIPT)]
    if platform == "fedora":
        helper = ["/usr/bin/sudo", "-n", "-u", "ruwac-package-test", "--", *helper]
    completed = subprocess.run(
        helper, input=json.dumps(payload),
        text=True, capture_output=True, check=True, timeout=300,
    )
    receipt = json.loads(completed.stdout)
    require(receipt.get("id") == identifier, "The helper returned an unrelated receipt")
    return receipt


def result(operation, review=None, *, platform="debian"):
    receipt = request(operation, review, platform=platform)
    require("result" in receipt, receipt.get("issue", "Missing package operation result"))
    return receipt["result"]


def command(*args, timeout=150):
    return subprocess.check_output(args, text=True, timeout=timeout).strip()


def installed_version():
    query = subprocess.run(
        ["/usr/bin/dpkg-query", "--show", "--showformat=${db:Status-Status}\t${Version}", "ruwac"],
        text=True, capture_output=True, timeout=12,
    )
    if query.returncode == 1:
        return None
    query.check_returncode()
    state, version = query.stdout.split("\t")
    return version if state == "installed" else None


def check_debian():
    require(installed_version() is None, "A fresh runner with no RUWAC package is required")
    status = result("inspect")
    require(status["supported"] and not status["installed"], "Expected a supported empty Debian package state")
    reviewed = status["debian"]
    version = reviewed["tag"][1:] + "-1"
    changed = dict(reviewed, digest="f" * 64 if reviewed["digest"] != "f" * 64 else "e" * 64)
    rejected = request("install", changed)
    require("review" in rejected.get("issue", "").lower() and installed_version() is None,
            "A changed artifact review must fail before invoking APT")
    require(result("install", reviewed)["changed"] and installed_version() == version,
            "APT did not install the reviewed package version")
    require(result("inspect")["managed"], "The installed Debian package was not recognized")
    require(not result("maintain", reviewed)["changed"] and installed_version() == version,
            "The reviewed current release should require no update")
    command("/usr/bin/apt-get", "-y", "purge", "ruwac")

    with tempfile.TemporaryDirectory(prefix="ruwac-old-package-") as directory:
        archive = Path(directory) / "ruwac_0.4.96-1_amd64.deb"
        command("curl", "--fail", "--location", "--silent", "--show-error", "--max-time", "50",
                "--output", str(archive), OLD_URL)
        require(hashlib.sha256(archive.read_bytes()).hexdigest() == OLD_SHA256, "The earlier published package digest changed")
        command("/usr/bin/apt-get", "-y", "--no-install-recommends", "install", str(archive))
    require(installed_version() == "0.4.96-1", "Expected the older official package before maintenance")
    require(result("maintain", reviewed)["changed"] and installed_version() == version,
            "APT did not update to the exact reviewed release")
    require(reviewed["tag"][1:] in command("/usr/bin/ruwac", "--version"), "Installed binary reports a different release")
    print(f"Verified APT fresh install, current-package no-op, and reviewed upgrade to {version} ({reviewed['commit']}).")



def check_fedora():
    require(Path("/.dockerenv").is_file() and Path("/etc/fedora-release").is_file(),
            "Fedora acceptance requires the disposable container")
    marker = Path("/system-update")
    status_file = Path("/var/lib/ruwac/package-update.json")
    require(not marker.exists() and not marker.is_symlink() and not status_file.exists(),
            "Fedora acceptance requires a fresh update state")
    require(result("inspect", platform="fedora") == dict(supported=True, installed=False, managed=False),
            "Fedora acceptance requires a fresh container with no RUWAC package")
    require(result("install", platform="fedora")["changed"], "COPR did not install the package")
    status = result("inspect", platform="fedora")
    require(status["managed"] and "fedora" in status, "Expected the RPM-owned shared COPR updater")
    review = status["fedora"]
    installed = review["installed"]
    require(command("/usr/bin/rpm", "-q", "--qf", "%{VERSION}-%{RELEASE}", "ruwac") == installed,
            "The reviewed version must match the installed RPM")

    def maintain_with_running_engine():
        require(status.get("fedora_can_check_updates") is True, "The current Fedora package must support read-only inspection")
        require(result("inspect-fedora", platform="fedora") == {"packages": {}} and not status_file.exists(),
                "Checking an up-to-date Fedora installation must leave its update status unchanged")
        wrong_version = "0.6.1-1.fc44"
        rejected = request("maintain", dict(installed=wrong_version), platform="fedora")
        require("review" in rejected.get("issue", "").lower() and not status_file.exists(),
                "A stale review must stop before invoking the installed updater")
        marker.symlink_to("/var/lib/ruwac-fixture-offline-transaction")
        try:
            deferred = request("maintain", review, platform="fedora")
            report = json.loads(status_file.read_text())
            require("issue" in deferred and report["result"] == "deferred" and report["installed"] == installed,
                    "The packaged updater must defer while an offline transaction is queued")
        finally:
            marker.unlink()
        current = result("maintain", review, platform="fedora")
        report = json.loads(status_file.read_text())
        require(not current["changed"] and report["result"] == "current" and report["installed"] == installed,
                "The manual updater must leave the current installed version in place")

    with tempfile.TemporaryDirectory(prefix="ruwac-copr-pty-") as state:
        verify_pty(Path("/usr/bin/ruwac"), Path(state), while_running=maintain_with_running_engine)
    print(f"Verified shared Fedora COPR install, stale review rejection, offline deferral, and manual maintenance of {installed} with an unchanged PTY.")


if __name__ == "__main__":
    require(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.environ.get("RUNNER_OS") == "Linux" and os.environ.get("RUNNER_ARCH") == "X64" and os.geteuid() == 0,
            "This acceptance installs packages only on a disposable GitHub-hosted x64 Linux runner")
    checks = {"debian": check_debian, "fedora": check_fedora}
    if len(sys.argv) != 2 or sys.argv[1] not in checks:
        raise SystemExit("Specify debian or fedora")
    checks[sys.argv[1]]()

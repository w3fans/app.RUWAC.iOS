from contextlib import nullcontext
import hashlib
import json
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "RUWAC/Resources/remote-ruwac-packages.py"
SPEC = spec_from_file_location("ruwac_packages", SCRIPT)
PACKAGES = module_from_spec(SPEC)
SPEC.loader.exec_module(PACKAGES)


class PackageContractTests(unittest.TestCase):
    def setUp(self):
        platform_check = patch.object(PACKAGES, 'debian_qualified', return_value=False)
        platform_check.start()
        self.addCleanup(platform_check.stop)

    def test_inspection_never_enters_the_mutation_lane(self):
        with patch.object(PACKAGES, "default_binary", return_value="/usr/bin/ruwac"), \
                patch.object(PACKAGES, "distribution_install", return_value=True), \
                patch.object(PACKAGES, "fedora_copr_supported", return_value=True), \
                patch.object(PACKAGES, "copr_setup") as transaction:
            self.assertEqual(PACKAGES.package_operation("inspect"),
                             {"supported": True, "installed": True, "managed": True})
            transaction.assert_not_called()

    def test_verified_fedora_updater_defines_the_route_without_a_mirror_probe(self):
        review = {'installed': '0.6.13-1.fc44'}
        with patch.object(PACKAGES, 'default_binary', return_value=PACKAGES.FEDORA_BINARY), \
                patch.object(PACKAGES, 'distribution_install', return_value=True), \
                patch.object(PACKAGES, 'inspect_fedora_updater', return_value=review), \
                patch.object(PACKAGES, 'fedora_copr_supported', side_effect=RuntimeError('mirror unavailable')) as probe, \
                patch.object(PACKAGES, 'run_reviewed_fedora_update', return_value={'changed': False}) as apply:
            self.assertEqual(PACKAGES.package_operation('inspect'), {
                'supported': True, 'installed': True, 'managed': True,
                'fedora': review, 'fedora_can_check_updates': True,
            })
            apply.assert_not_called()
            self.assertEqual(PACKAGES.package_operation('maintain', fedora=review), {'changed': False})
            apply.assert_called_once_with(PACKAGES.FEDORA_BINARY, review)
            probe.assert_not_called()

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

        def run(args, timeout=120, *, env=None):
            self.assertIsNone(env)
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


class FedoraUpdaterTests(unittest.TestCase):
    def test_only_the_shared_rpm_owned_updater_is_offered(self):
        def command(argv, timeout):
            if argv[1] == '-qf':
                return subprocess.CompletedProcess(argv, 0, b'ruwac', b'')
            return subprocess.CompletedProcess(argv, 0, PACKAGES.COPR_REPO.encode(), b'')

        with patch.object(PACKAGES, 'distribution_install', return_value=True), \
                patch.object(PACKAGES, 'trusted_fedora_file', return_value=True), \
                patch.object(PACKAGES, 'fedora_copr_chroot', return_value='fedora-44-x86_64'), \
                patch.object(PACKAGES, 'package_run', side_effect=command), \
                patch.object(PACKAGES, 'installed_fedora_rpm', return_value='0.6.2-1.fc44') as rpm:
            self.assertEqual(PACKAGES.inspect_fedora_updater(PACKAGES.FEDORA_BINARY),
                             {'installed': '0.6.2-1.fc44'})
            rpm.return_value = '0.6.1-1.fc44'
            self.assertIsNone(PACKAGES.inspect_fedora_updater(PACKAGES.FEDORA_BINARY))
            self.assertIsNone(PACKAGES.inspect_fedora_updater('/home/example/.local/bin/ruwac'))

    def test_stale_review_and_failed_updater_never_fall_back_to_dnf(self):
        review = {'installed': '0.6.2-1.fc44'}
        with patch.object(PACKAGES, 'inspect_fedora_updater', return_value={'installed': '0.6.3-1.fc44'}), \
                patch.object(PACKAGES.subprocess, 'run') as invoke:
            with self.assertRaisesRegex(RuntimeError, 'update route changed'):
                PACKAGES.run_reviewed_fedora_update(PACKAGES.FEDORA_BINARY, review)
            invoke.assert_not_called()
        with patch.object(PACKAGES, 'inspect_fedora_updater', return_value=review), \
                patch.object(PACKAGES.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)) as invoke:
            with self.assertRaisesRegex(RuntimeError, 'did not confirm completion'):
                PACKAGES.run_reviewed_fedora_update(PACKAGES.FEDORA_BINARY, review)
            invoke.assert_called_once()

    def test_read_only_update_check_reports_cli_and_desktop_candidates(self):
        review = {'installed': '0.6.13-1.fc44'}
        requested = b'ruwac 0.6.14-1.fc44\nruwac-desktop 1:0.6.14-1.fc44\n'
        with patch.object(PACKAGES, 'inspect_fedora_updater', return_value=review), \
                patch.object(PACKAGES, 'package_run', return_value=subprocess.CompletedProcess([], 0, requested)) as command:
            self.assertEqual(PACKAGES.check_fedora_updates(PACKAGES.FEDORA_BINARY), {
                'packages': {'ruwac': '0.6.14-1.fc44', 'ruwac-desktop': '1:0.6.14-1.fc44'},
            })
            command.assert_called_once_with([PACKAGES.FEDORA_UPDATER, '--check'], 32,
                                            env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'})
            command.return_value = subprocess.CompletedProcess([], 0, b'')
            self.assertEqual(PACKAGES.check_fedora_updates(PACKAGES.FEDORA_BINARY), {'packages': {}})

    def test_update_check_refuses_an_old_updater_and_invalid_candidates(self):
        with patch.object(PACKAGES, 'inspect_fedora_updater', return_value={'installed': '0.6.5-1.fc44'}) as inspect, \
                patch.object(PACKAGES, 'package_run') as command:
            with self.assertRaisesRegex(RuntimeError, '0.6.6 or newer'):
                PACKAGES.check_fedora_updates(PACKAGES.FEDORA_BINARY)
            command.assert_not_called()
            inspect.return_value = {'installed': '0.6.6-1.fc44'}
            for output in (b'ruwac 0.6.7\nruwac 0.6.8\n', b'another-package 1.0\n', b'ruwac not-a-version\n'):
                with self.subTest(output=output):
                    command.return_value = subprocess.CompletedProcess([], 0, output)
                    with self.assertRaisesRegex(RuntimeError, 'invalid package list'):
                        PACKAGES.check_fedora_updates(PACKAGES.FEDORA_BINARY)
            command.return_value = subprocess.CompletedProcess([], 1, b'')
            with self.assertRaisesRegex(RuntimeError, 'Could not check'):
                PACKAGES.check_fedora_updates(PACKAGES.FEDORA_BINARY)

    def test_exact_manual_command_uses_fixed_environment_and_checks_version(self):
        review = {'installed': '0.6.2-1.fc44'}
        with patch.object(PACKAGES, 'inspect_fedora_updater', return_value=review), \
                patch.object(PACKAGES.os, 'geteuid', return_value=1000), \
                patch.object(PACKAGES, 'installed_fedora_rpm', return_value='0.6.3-1.fc44'), \
                patch.object(PACKAGES.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as invoke:
            receipt = PACKAGES.run_reviewed_fedora_update(PACKAGES.FEDORA_BINARY, review)
        self.assertTrue(receipt['changed'])
        self.assertIn('0.6.3-1.fc44', receipt['status'])
        self.assertEqual(invoke.call_args.args[0], ['/usr/bin/sudo', '-n', '--', PACKAGES.FEDORA_UPDATER, '--manual'])
        self.assertEqual(invoke.call_args.kwargs['env'], {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'})


class DebianPackageContractTests(unittest.TestCase):
    def setUp(self):
        self.name = 'ruwac_0.6.1-1_amd64.deb'
        self.package = b'verified Debian fixture'
        self.review = {
            'tag': 'v0.6.1', 'commit': '1' * 40,
            'digest': hashlib.sha256(self.package).hexdigest(),
        }
        self.blobs = {
            self.name: self.package,
            self.name + '.sha256': f"{self.review['digest']}  {self.name}\n".encode(),
            self.name + '.sigstore.json': b'fixture attestation',
        }
        self.assets = {file: ('https://github.com/download/' + file, len(data), hashlib.sha256(data).hexdigest())
                       for file, data in self.blobs.items()}

    def test_review_is_read_only_and_refuses_a_replaced_release(self):
        with patch.object(PACKAGES, 'debian_requirements', return_value=None), \
                patch.object(PACKAGES, 'installed_debian_version', return_value=None), \
                patch.object(PACKAGES, 'latest_debian_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'require_package_success') as invoke:
            status = PACKAGES.debian_package_operation('inspect', None, None)
            self.assertEqual(status['debian'], self.review)
            changed = dict(self.review, digest='3' * 64)
            with self.assertRaisesRegex(RuntimeError, 'published RUWAC package changed'):
                PACKAGES.debian_package_operation('install', changed, None)
            invoke.assert_not_called()

    def test_install_checks_provenance_and_metadata_before_apt(self):
        executed = []

        verification_env = None

        def invoke(argv, message, timeout, *, env=None):
            nonlocal verification_env
            if argv[0].endswith('gh'):
                verification_env = env
                self.assertEqual(Path(env['GH_CONFIG_DIR']).stat().st_mode & 0o777, 0o700)
            executed.append(argv)
            if argv[0].endswith('dpkg-deb'):
                field = {'Package': 'ruwac', 'Version': '0.6.1-1', 'Architecture': 'amd64'}[argv[-1]]
                return subprocess.CompletedProcess(argv, 0, field.encode(), b'')
            return subprocess.CompletedProcess(argv, 0, b'', b'')

        secrets = {'GH_TOKEN': 'personal-token', 'GH_HOST': 'unrelated.example',
                   'GH_CONFIG_DIR': '/account/gh', 'HTTPS_PROXY': 'https://proxy.example'}
        with patch.dict(PACKAGES.os.environ, secrets), \
                patch.object(PACKAGES, 'debian_requirements', return_value=None), \
                patch.object(PACKAGES, 'installed_debian_version', side_effect=[None, None, '0.6.1-1']), \
                patch.object(PACKAGES, 'default_binary', return_value=None), \
                patch.object(PACKAGES, 'latest_debian_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'release_bytes', side_effect=lambda url, limit: self.blobs[url.rsplit('/', 1)[-1]]), \
                patch.object(PACKAGES.shutil, 'which', return_value='/usr/bin/gh'), \
                patch.object(PACKAGES.os, 'geteuid', return_value=1000), \
                patch.object(PACKAGES, 'require_package_success', side_effect=invoke):
            receipt = PACKAGES.debian_package_operation('install', self.review, None)
        self.assertTrue(receipt['changed'])
        self.assertEqual(executed[0][:3], ['/usr/bin/gh', 'attestation', 'verify'])
        self.assertIn(self.review['commit'], executed[0])
        self.assertIn('refs/tags/v0.6.1', executed[0])
        self.assertIn('--deny-self-hosted-runners', executed[0])
        self.assertNotIn('GH_TOKEN', verification_env)
        self.assertNotIn('GH_HOST', verification_env)
        self.assertNotEqual(verification_env['GH_CONFIG_DIR'], secrets['GH_CONFIG_DIR'])
        self.assertEqual(verification_env['GH_PROMPT_DISABLED'], '1')
        self.assertEqual(verification_env['HTTPS_PROXY'], secrets['HTTPS_PROXY'])
        self.assertEqual([argv[-1] for argv in executed[1:4]], ['Package', 'Version', 'Architecture'])
        self.assertEqual(executed[4][:6], ['/usr/bin/sudo', '-n', '--', '/usr/bin/apt-get', '-y', '--no-install-recommends'])
        self.assertEqual(executed[4][-2], 'install')

    def test_maintenance_refuses_a_downgrade_before_downloading(self):
        comparison = subprocess.CompletedProcess(['dpkg'], 0, b'', b'')
        with patch.object(PACKAGES, 'debian_requirements', return_value=None), \
                patch.object(PACKAGES, 'installed_debian_version', return_value='0.6.2-1'), \
                patch.object(PACKAGES, 'latest_debian_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'package_run', return_value=comparison), \
                patch.object(PACKAGES, 'release_bytes') as download:
            with self.assertRaisesRegex(RuntimeError, 'newer RUWAC package'):
                PACKAGES.debian_package_operation('maintain', self.review, '/usr/bin/ruwac')
            download.assert_not_called()

    def test_bad_release_digest_and_provenance_never_reach_apt(self):
        with patch.object(PACKAGES, 'debian_requirements', return_value=None), \
                patch.object(PACKAGES, 'installed_debian_version', return_value=None), \
                patch.object(PACKAGES, 'latest_debian_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'release_bytes', return_value=b'wrong bytes'), \
                patch.object(PACKAGES, 'require_package_success') as invoke:
            with self.assertRaisesRegex(RuntimeError, 'failed its GitHub checksum'):
                PACKAGES.debian_package_operation('install', self.review, None)
            invoke.assert_not_called()
        with patch.object(PACKAGES, 'debian_requirements', return_value=None), \
                patch.object(PACKAGES, 'installed_debian_version', return_value=None), \
                patch.object(PACKAGES, 'latest_debian_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'release_bytes', side_effect=lambda url, limit: self.blobs[url.rsplit('/', 1)[-1]]), \
                patch.object(PACKAGES.shutil, 'which', return_value='/usr/bin/gh'), \
                patch.object(PACKAGES, 'require_package_success', side_effect=RuntimeError('provenance denied')) as invoke:
            with self.assertRaisesRegex(RuntimeError, 'provenance denied'):
                PACKAGES.debian_package_operation('install', self.review, None)
            invoke.assert_called_once()
            self.assertEqual(invoke.call_args.args[0][:3], ['/usr/bin/gh', 'attestation', 'verify'])


class PerUserPackageTests(unittest.TestCase):
    def setUp(self):
        self.prefix = Path('/fixture/home/.local')
        self.name = 'ruwac-0.6.3-fedora44-x86_64-testing.tar.gz'
        self.review = dict(tag='v0.6.3', commit='a' * 40, digest='b' * 64, installed=None, desktop=False)
        self.assets = {self.name: ('package', 1, 'b' * 64), self.name + '.sigstore.json': ('attestation', 1, 'c' * 64)}

    def test_release_without_fedora_assets_can_be_reviewed_from_source(self):
        names = ('quality', 'privacy')
        jobs = [{'name': name, 'conclusion': 'success'} for name in names]
        run = dict(id=1, head_sha=self.review['commit'], head_branch='main', path='.github/workflows/quality.yml')
        release = {'assets': [{'name': 'ruwac_0.6.3-1_amd64.deb'}]}
        with patch.object(PACKAGES, 'stable_linux_release', return_value=(release, self.review['tag'])), \
                patch.object(PACKAGES, 'release_commit', return_value=self.review['commit']), \
                patch.object(PACKAGES, 'api_object', side_effect=[{'workflow_runs': [run]}, {'jobs': jobs}]):
            review, _, assets = PACKAGES.per_user_release(None, False, ('testing-bundle', 'source-build'))
        self.assertEqual(review, {key: value for key, value in self.review.items() if key != 'digest'}
                         | {'delivery': 'source-build'})
        self.assertEqual(assets, {})

        with patch.object(PACKAGES, 'stable_linux_release', return_value=(release, self.review['tag'])), \
                patch.object(PACKAGES, 'release_commit', return_value=self.review['commit']):
            with self.assertRaisesRegex(RuntimeError, 'lacks source build tools'):
                PACKAGES.per_user_release(None, False, ('testing-bundle',))

        release['assets'].append({'name': self.name + '.sigstore.json'})
        with patch.object(PACKAGES, 'stable_linux_release', return_value=(release, self.review['tag'])), \
                patch.object(PACKAGES, 'release_commit', return_value=self.review['commit']):
            with self.assertRaisesRegex(RuntimeError, 'lacks a required asset'):
                PACKAGES.per_user_release(None, False, ('testing-bundle', 'source-build'))

    def test_per_user_review_is_read_only_and_refuses_a_replaced_release(self):
        with patch.object(PACKAGES, 'user_package_deliveries', return_value=('testing-bundle',)), \
                patch.object(PACKAGES, 'installed_user_package', return_value=(None, False)), \
                patch.object(PACKAGES, 'per_user_release', return_value=(self.review, self.name, self.assets)), \
                patch.object(PACKAGES, 'download_release_asset') as download:
            status = PACKAGES.per_user_operation('inspect-user', None, None, self.prefix)
            self.assertEqual(status['user'], self.review)
            self.assertFalse(status['installed'])
            with self.assertRaisesRegex(RuntimeError, 'changed'):
                PACKAGES.per_user_operation('install', dict(self.review, digest='c' * 64), None, self.prefix)
            download.assert_not_called()

    def test_approval_uses_exact_attestation_without_sudo_and_retains_desktop(self):
        selected = str(self.prefix / 'bin/ruwac')
        review = dict(self.review, installed='0.6.2', desktop=True)
        with patch.object(PACKAGES, 'user_package_deliveries', return_value=('testing-bundle',)), \
                patch.object(PACKAGES, 'installed_user_package',
                             side_effect=[('0.6.2', True), ('0.6.2', True), ('0.6.3', True)]), \
                patch.object(PACKAGES, 'per_user_release', return_value=(review, self.name, self.assets)), \
                patch.object(PACKAGES, 'download_release_asset') as download, \
                patch.object(PACKAGES, 'verify_package_provenance') as verify, \
                patch.object(PACKAGES, 'unpack_user_bundle', return_value=Path('/fixture/attested')), \
                patch.object(PACKAGES, 'default_binary', return_value=selected), \
                patch.object(PACKAGES, 'user_update_lock', return_value=nullcontext()), \
                patch.object(PACKAGES, 'require_package_success') as installer:
            result = PACKAGES.per_user_operation('maintain', review, selected, self.prefix)
        self.assertTrue(result['changed'])
        self.assertEqual(download.call_count, 2)
        self.assertEqual(verify.call_args.args[2], review)
        argv = installer.call_args.args[0]
        self.assertEqual(argv[1:], ['/fixture/attested/install-user.py', '--build-root', '/fixture/attested',
                                   '--prefix', str(self.prefix), '--desktop'])

    def test_current_user_release_checks_the_exact_commit_without_reinstalling(self):
        selected = str(self.prefix / 'bin/ruwac')
        review = dict(self.review, installed='0.6.3')
        with patch.object(PACKAGES, 'user_package_deliveries', return_value=('testing-bundle',)), \
                patch.object(PACKAGES, 'installed_user_package', return_value=('0.6.3', False)) as installed, \
                patch.object(PACKAGES, 'per_user_release', return_value=(review, self.name, self.assets)), \
                patch.object(PACKAGES, 'download_release_asset') as download:
            result = PACKAGES.per_user_operation('maintain', review, selected, self.prefix)
            self.assertFalse(result['changed'])
            installed.assert_called_with(self.prefix, selected, expected_commit=review['commit'])
            installed.side_effect = [('0.6.3', False), RuntimeError('Receipt commit changed')]
            with self.assertRaisesRegex(RuntimeError, 'Receipt commit changed'):
                PACKAGES.per_user_operation('maintain', review, selected, self.prefix)
            download.assert_not_called()

    def test_source_approval_cannot_switch_to_the_bundle_or_another_commit(self):
        review = dict(self.review, delivery='source-build')
        review.pop('digest')
        with patch.object(PACKAGES, 'user_package_deliveries', return_value=('source-build',)), \
                patch.object(PACKAGES, 'installed_user_package', return_value=(None, False)), \
                patch.object(PACKAGES, 'per_user_release', return_value=(review, self.name, self.assets)), \
                patch.object(PACKAGES, 'build_user_source') as build:
            self.assertEqual(PACKAGES.per_user_operation('inspect-user', None, None, self.prefix)['user'], review)
            for approved in (self.review, dict(review, commit='f' * 40)):
                with self.assertRaisesRegex(RuntimeError, 'changed'):
                    PACKAGES.per_user_operation('install', approved, None, self.prefix)
            build.assert_not_called()

    def test_source_checkout_refuses_a_moved_ref_before_running_cargo(self):
        review = dict(self.review, delivery='source-build')
        with tempfile.TemporaryDirectory() as scratch, \
                patch.dict(PACKAGES.os.environ, {'GIT_CONFIG_COUNT': '1', 'GIT_ASKPASS': 'unexpected',
                                                     'CARGO_HOME': 'unexpected', 'RUSTFLAGS': 'unexpected'}), \
                patch.object(PACKAGES, 'run_source_build') as build, \
                patch.object(PACKAGES, 'require_package_success', return_value=subprocess.CompletedProcess(
                    [], 0, stdout=b'b' * 40 + b'\n')) as git:
            with self.assertRaisesRegex(RuntimeError, 'tag changed'):
                PACKAGES.build_user_source(Path(scratch), review)
            build.assert_not_called()
            self.assertEqual(git.call_args_list[1].args[0][-2:],
                             ['https://github.com/w3fans/RUWAC.git', 'refs/tags/v0.6.3'])
            env = git.call_args.kwargs['env']
            self.assertFalse({'GIT_CONFIG_COUNT', 'GIT_ASKPASS', 'RUSTFLAGS'} & env.keys())
            self.assertEqual(env['CARGO_HOME'], str(Path(scratch) / 'cargo'))

    def test_source_install_uses_the_locked_checkout_and_official_installer(self):
        review = dict(self.review, delivery='source-build')
        review.pop('digest')
        selected = str(self.prefix / 'bin/ruwac')
        with tempfile.TemporaryDirectory() as cache, \
                patch.object(PACKAGES, 'user_package_deliveries', return_value=('testing-bundle', 'source-build')), \
                patch.object(PACKAGES, 'installed_user_package',
                             side_effect=[(None, False), (None, False), ('0.6.3', False)]) as installed, \
                patch.object(PACKAGES, 'per_user_release', return_value=(review, self.name, self.assets)), \
                patch.object(PACKAGES, 'user_update_lock', return_value=nullcontext(Path(cache))), \
                patch.object(PACKAGES, 'default_binary', side_effect=[None, selected]), \
                patch.object(PACKAGES, 'build_user_source', return_value=(Path('/fixture/source'), Path('/fixture/target'), {})) as build, \
                patch.object(PACKAGES, 'require_package_success') as installer, \
                patch.object(PACKAGES, 'download_release_asset') as download:
            result = PACKAGES.per_user_operation('install', review, None, self.prefix)
            self.assertEqual(build.call_args.args[0].parent, Path(cache))
        self.assertTrue(result['changed'])
        download.assert_not_called()
        self.assertEqual(installer.call_args.args[0][1:], ['/fixture/source/scripts/install-user.py', '--build-root',
                         '/fixture/source', '--prefix', str(self.prefix), '--target-dir', '/fixture/target'])
        installed.assert_called_with(self.prefix, selected, review['commit'])

    def test_user_route_checks_an_owned_receipt_and_does_not_follow_redirected_paths(self):
        with tempfile.TemporaryDirectory() as scratch:
            prefix = Path(scratch) / '.local'
            base = prefix / 'lib/ruwac'
            release = base / 'releases/0.6.3'
            release.mkdir(parents=True)
            commands = prefix / 'bin'
            commands.mkdir()
            (base / 'current').symlink_to('releases/0.6.3')
            (commands / 'ruwac').symlink_to('../lib/ruwac/current/ruwac')
            binary = release / 'ruwac'
            binary.write_bytes(b'checked binary')
            binary.chmod(0o700)
            receipt = release / 'installation.json'
            receipt.write_text(json.dumps({'version': '0.6.3', 'source_commit': 'a' * 40, 'dirty': False,
                                           'artifacts': {'ruwac': hashlib.sha256(binary.read_bytes()).hexdigest()}}))
            receipt.chmod(0o600)
            self.assertEqual(PACKAGES.installed_user_package(prefix, str(commands / 'ruwac')), ('0.6.3', False))
            binary.write_bytes(b'unexpected content')
            with self.assertRaisesRegex(RuntimeError, 'differs from its receipt'):
                PACKAGES.installed_user_package(prefix, str(commands / 'ruwac'))
            redirected = Path(scratch) / 'redirected'
            redirected.symlink_to(prefix)
            with self.assertRaisesRegex(RuntimeError, 'directory is unsafe'):
                PACKAGES.installed_user_package(redirected, None)


if __name__ == "__main__":
    unittest.main()

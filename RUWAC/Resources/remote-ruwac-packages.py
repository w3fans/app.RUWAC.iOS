"""Manage reviewed Fedora, Debian and per-user packages over SSH."""
from contextlib import ExitStack, contextmanager
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from uuid import UUID

COPR_PROJECT='zvegelj/apps'
COPR_REPO='copr:copr.fedorainfracloud.org:zvegelj:apps'
LEGACY_COPR_PROJECT='zvegelj/ruwac'
LEGACY_COPR_REPO='copr:copr.fedorainfracloud.org:zvegelj:ruwac'
STRICT_COPR=['--repo='+COPR_REPO,'--setopt='+COPR_REPO+'.skip_if_unavailable=0']
FEDORA_REPOS={'fedora','updates','rawhide'}
FEDORA_BINARY = '/usr/bin/ruwac'
FEDORA_UPDATER = '/usr/libexec/ruwac/package-update'
FEDORA_UPDATE_VERSION = re.compile(r'[0-9][0-9A-Za-z._+~^:-]{0,127}')
FEDORA_RPM = re.compile(r'(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})-[0-9A-Za-z._+~]{1,80}')


def trusted_fedora_file(name):
    try:
        info = os.lstat(name)
        return stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022
    except OSError:
        return False


def installed_fedora_rpm():
    result = package_run(['/usr/bin/rpm', '-q', '--qf', '%{VERSION}-%{RELEASE}', 'ruwac'], 12)
    version = result.stdout.decode().strip() if result.returncode == 0 else ''
    return version if FEDORA_RPM.fullmatch(version) else None


def inspect_fedora_updater(existing):
    if (existing != FEDORA_BINARY or not distribution_install()
            or not all(trusted_fedora_file(path) for path in (FEDORA_BINARY, FEDORA_UPDATER))
            or fedora_copr_chroot() is None):
        return None
    version = installed_fedora_rpm()
    release = FEDORA_RPM.fullmatch(version or '')
    if not release or tuple(map(int, release.groups())) < (0, 6, 2):
        return None
    for path in (FEDORA_BINARY, FEDORA_UPDATER):
        owner = package_run(['/usr/bin/rpm', '-qf', '--qf', '%{NAME}', path], 12)
        if owner.returncode != 0 or owner.stdout != b'ruwac':
            return None
    repositories = package_run(['/usr/bin/dnf', '-q', 'repolist', '--enabled'], 30)
    if repositories.returncode != 0:
        return None
    enabled = {line.split()[0] for line in repositories.stdout.decode().splitlines() if line.strip()}
    if COPR_REPO not in enabled or LEGACY_COPR_REPO in enabled:
        return None
    return {'installed': version}


def supports_fedora_update_check(review):
    release = FEDORA_RPM.fullmatch(review['installed'])
    return release is not None and tuple(map(int, release.groups())) >= (0, 6, 6)


def check_fedora_updates(existing):
    review = inspect_fedora_updater(existing)
    if review is None or not supports_fedora_update_check(review):
        raise RuntimeError('Checking Fedora updates requires the verified RUWAC 0.6.6 or newer package updater.')
    result = package_run([FEDORA_UPDATER, '--check'], 32, env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'})
    if result.returncode:
        raise RuntimeError('Could not check the shared Fedora COPR for updates.')
    if len(result.stdout) > 512:
        raise RuntimeError('The Fedora updater returned an invalid package list.')
    packages = {}
    for line in result.stdout.decode('ascii').splitlines():
        package, _, version = line.partition(' ')
        if (package not in {'ruwac', 'ruwac-desktop'} or package in packages
                or not FEDORA_UPDATE_VERSION.fullmatch(version)):
            raise RuntimeError('The Fedora updater returned an invalid package list.')
        packages[package] = version
    return {'packages': packages}


def run_reviewed_fedora_update(existing, review):
    if inspect_fedora_updater(existing) != review:
        raise RuntimeError('The installed Fedora package or its update route changed. Review the current packages again.')
    command = [FEDORA_UPDATER, '--manual']
    if os.geteuid():
        command = ['/usr/bin/sudo', '-n', '--'] + command
    result = subprocess.run(command, env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'}, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=360)
    if result.returncode != 0:
        raise RuntimeError('The Fedora updater did not confirm completion. Check the host packages before trying again.')
    installed = installed_fedora_rpm()
    if not installed:
        raise RuntimeError('Could not confirm the installed Fedora package. Check the host before trying again.')
    if installed == review['installed']:
        return {'status': 'RUWAC packages are current.', 'changed': False}
    return {'status': 'Updated RUWAC to ' + installed + '. Running terminals keep their engine.', 'changed': True}

def distribution_install():
    try:
        marker=Path('/usr/share/ruwac/rpm-installation.json')
        return marker.stat().st_size<=8192 and json.loads(marker.read_text()).get('kind')=='distribution'
    except (OSError,ValueError):return False

def default_binary():
    # Match all later RPC calls: the package takes precedence over a per-user copy.
    for candidate in (Path('/usr/bin/ruwac'),Path('/usr/local/bin/ruwac'),Path.home()/'.local/bin/ruwac'):
        if candidate.is_file() and os.access(candidate,os.X_OK):return str(candidate)
    return shutil.which('ruwac')

def fedora_copr_chroot():
    if not shutil.which('dnf') or platform.machine() != 'x86_64':
        return None
    try:
        release = dict(line.split('=', 1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
    except (OSError, ValueError):
        raise RuntimeError('Could not verify the Fedora release on this host.') from None
    if release.get('ID', '').strip('"') != 'fedora':
        return None
    rawhide = any(release.get(key, '').strip('"').lower() == 'rawhide'
                 for key in ('VERSION_ID', 'VERSION_CODENAME', 'VARIANT_ID'))
    version = 'rawhide' if rawhide else release.get('VERSION_ID', '').strip('"')
    if rawhide or re.fullmatch(r'[0-9]{1,3}', version):
        return 'fedora-' + version + '-x86_64'
    return None


def fedora_copr_supported():
    chroot = fedora_copr_chroot()
    if chroot is None:
        return False
    url = 'https://download.copr.fedorainfracloud.org/results/' + COPR_PROJECT + '/' + chroot + '/repodata/repomd.xml'
    try:
        with urllib.request.urlopen(urllib.request.Request(url,method='HEAD'),timeout=8) as response:
            return response.status==200
    except urllib.error.HTTPError as error:
        if error.code==404:return False
        raise RuntimeError('COPR repository availability could not be checked; retry when online') from None
    except (OSError,ValueError):raise RuntimeError('COPR repository availability could not be checked; retry when online') from None

def package_run(args, timeout=120, *, env=None):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout, env=env)

def require_package_success(args, message, timeout=120, *, env=None):
    result = package_run(args, timeout, env=env)
    if result.returncode:
        raise RuntimeError(message)
    return result

def copr_setup(existing):
    """Run after explicit approval, using the host's own passwordless sudo policy."""
    guidance='An administrator can run sudo dnf copr enable '+COPR_PROJECT+' and use DNF to install or upgrade RUWAC, then reconnect.'
    try:
        if not fedora_copr_supported():
            if distribution_install():return {'status':'Package-managed RUWAC retained; there is no supported shared COPR build.','changed':False}
            return None
        result=require_package_success(['dnf','-q','repolist','--enabled'],'Fedora repository query failed',30)
        enabled={line.split()[0] for line in result.stdout.decode().splitlines() if line.strip()}
        dependencies=sorted(FEDORA_REPOS & enabled)
        if not dependencies:raise RuntimeError('No supported Fedora dependency repository is enabled')
        sources=STRICT_COPR+['--repo='+name for name in dependencies]
        managed=distribution_install()
        legacy=LEGACY_COPR_REPO in enabled
        shared=COPR_REPO in enabled
        if not shared:
            if package_run(['dnf','copr','--help'],20).returncode:
                require_package_success(['sudo','-n','dnf','-y','install']+['--repo='+name for name in dependencies]+['dnf5-plugins'],
                                        'Installing the COPR plugin requires administrator authorization')
            require_package_success(['sudo','-n','dnf','-y','copr','enable',COPR_PROJECT],'Enabling the shared COPR requires administrator authorization')
        if not shared or legacy:
            require_package_success(['sudo','-n','dnf','config-manager','setopt',COPR_REPO+'.metadata_expire=300'],
                                    'Setting the shared COPR refresh interval requires administrator authorization')
        packages=['ruwac']
        if package_run(['rpm','-q','ruwac-desktop'],20).returncode==0:packages.append('ruwac-desktop')
        if managed:
            state=Path('/usr/lib/sysimage/libdnf5')
            protected=(state.is_dir() and not os.access(state,os.X_OK)) or ((state/'packages.toml').exists() and not os.access(state/'packages.toml',os.R_OK))
            prefix=['sudo','-n','dnf'] if protected else ['dnf']
            check=package_run(prefix+['-q','--refresh','check-upgrade']+STRICT_COPR+packages,60)
            if check.returncode==0:
                note='RUWAC is up to date from COPR '+COPR_PROJECT
                if legacy:note='No newer RUWAC package in '+COPR_PROJECT+'; the old repository remains enabled until migration succeeds.'
                return {'status':note,'changed':False}
            if check.returncode!=100:raise RuntimeError('Shared COPR update check failed')
            action='upgrade'
        else:
            action='upgrade' if package_run(['rpm','-q','ruwac'],20).returncode==0 else 'install'
        require_package_success(['sudo','-n','dnf','-y','--refresh',action]+sources+packages,
                                'Installing or upgrading the shared COPR package requires administrator authorization or failed')
        if not distribution_install():
            require_package_success(['sudo','-n','dnf','-y','--refresh','reinstall']+sources+packages,'COPR reinstall failed')
            if not distribution_install():raise RuntimeError('COPR package ownership could not be verified')
        note='RUWAC installed/updated from COPR '+COPR_PROJECT
        if legacy:
            try:
                require_package_success(['sudo','-n','dnf','copr','disable',LEGACY_COPR_PROJECT],'Disabling the old repository requires administrator authorization')
            except (OSError,ValueError,RuntimeError,subprocess.TimeoutExpired):
                note+='; ask the administrator to disable the old '+LEGACY_COPR_PROJECT+' repository'
        return {'status':note,'changed':True}
    except (OSError,ValueError,subprocess.TimeoutExpired,RuntimeError) as error:
        if existing:return {'status':'COPR update pending. '+str(error)+'. '+guidance,'changed':False}
        raise RuntimeError('Install RUWAC from COPR first. '+str(error)+'. '+guidance) from None


DEBIAN_RELEASES = {('debian', '12'), ('debian', '13'), ('ubuntu', '22.04'), ('ubuntu', '24.04')}
RELEASE_REPO = 'w3fans/RUWAC'
RELEASE_API = 'https://api.github.com/repos/' + RELEASE_REPO
RELEASE_DOWNLOAD = 'https://github.com/' + RELEASE_REPO + '/releases/download/'
RELEASE_WORKFLOW = RELEASE_REPO + '/.github/workflows/release.yml'
RELEASE_TAG = re.compile(r'v(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})')
COMMIT = re.compile(r'[0-9a-f]{40}')
DIGEST = re.compile(r'[0-9a-f]{64}')


class ReleaseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        start = urllib.parse.urlsplit(request.full_url)
        target = urllib.parse.urlsplit(new_url)
        allowed_hosts = {'github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}
        if (start.hostname not in allowed_hosts or target.hostname not in allowed_hosts or target.scheme != 'https'
                or target.username or target.password or target.port not in (None, 443)):
            raise RuntimeError('Unexpected URL for a RUWAC release asset.')
        return super().redirect_request(request, response, code, message, headers, new_url)


def release_bytes(url, limit):
    opener = urllib.request.build_opener(ReleaseRedirect())
    request = urllib.request.Request(url, headers={'User-Agent': 'RUWAC-package-review',
                                                   'Accept': 'application/vnd.github+json' if url.startswith(RELEASE_API) else '*/*'})
    with opener.open(request, timeout=16) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise RuntimeError('The RUWAC release response exceeds its size limit.')
    return data


def api_object(relative):
    result = json.loads(release_bytes(RELEASE_API + relative, 512 * 1024))
    if not isinstance(result, dict):
        raise RuntimeError('Unexpected GitHub release response.')
    return result


def debian_qualified():
    if platform.system() != 'Linux' or platform.machine() != 'x86_64':
        return False
    try:
        values = dict(line.split('=', 1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
        return (values.get('ID', '').strip('"'), values.get('VERSION_ID', '').strip('"')) in DEBIAN_RELEASES
    except (OSError, ValueError):
        return False


def debian_requirements():
    if not all(Path('/usr/bin', name).is_file() for name in ('apt-get', 'dpkg', 'dpkg-query', 'dpkg-deb')):
        return 'APT and dpkg are required for verified Debian package installation.'
    if os.geteuid() and not Path('/usr/bin/sudo').is_file():
        return 'The SSH account needs APT administrator access through passwordless sudo.'
    if not shutil.which('gh'):
        return 'GitHub CLI with attestation verification is required on this host.'
    return None


def installed_debian_version():
    result = package_run(['/usr/bin/dpkg-query', '--show', '--showformat=${Status}\n${Version}\n', 'ruwac'], 12)
    if result.returncode == 1:
        return None
    if result.returncode:
        raise RuntimeError('Could not inspect the installed RUWAC Debian package.')
    lines = result.stdout.decode().splitlines()
    if lines and lines[0] in ('deinstall ok config-files', 'purge ok not-installed'):
        return None
    if len(lines) != 2 or lines[0] != 'install ok installed':
        raise RuntimeError('Complete the host’s pending RUWAC package operation before retrying.')
    if not re.fullmatch(r'[0-9][0-9A-Za-z.+:~\-]{0,99}', lines[1]):
        raise RuntimeError('The installed RUWAC package version could not be verified.')
    return lines[1]


def release_commit(tag):
    ref = api_object('/git/ref/tags/' + tag)
    if ref.get('ref') != 'refs/tags/' + tag:
        raise RuntimeError('GitHub returned an unrelated RUWAC release tag.')
    target = ref.get('object') or {}
    if target.get('type') == 'tag' and COMMIT.fullmatch(target.get('sha') or ''):
        annotated = api_object('/git/tags/' + target['sha'])
        if annotated.get('sha') != target['sha'] or annotated.get('tag') != tag:
            raise RuntimeError('GitHub returned an unrelated annotated RUWAC tag.')
        target = annotated.get('object') or {}
    if target.get('type') != 'commit' or not COMMIT.fullmatch(target.get('sha') or ''):
        raise RuntimeError('Could not verify the exact RUWAC release commit.')
    return target['sha']


def stable_linux_release():
    release = api_object('/releases/latest')
    tag = release.get('tag_name') or ''
    if not RELEASE_TAG.fullmatch(tag) or release.get('draft') is not False or release.get('prerelease') is not False:
        raise RuntimeError('GitHub did not report a stable RUWAC release.')
    return release, tag


def verified_release_assets(release, tag, expected_sizes):
    assets = {}
    for name, limit in expected_sizes.items():
        matches = [asset for asset in release.get('assets', []) if isinstance(asset, dict) and asset.get('name') == name]
        if len(matches) != 1:
            raise RuntimeError('The stable RUWAC release lacks a required asset.')
        asset = matches[0]
        url = RELEASE_DOWNLOAD + tag + '/' + name
        digest = asset.get('digest') or ''
        if (asset.get('browser_download_url') != url or asset.get('state') != 'uploaded'
                or not isinstance(asset.get('size'), int) or not 0 < asset['size'] <= limit
                or not digest.startswith('sha256:') or not DIGEST.fullmatch(digest[7:])):
            raise RuntimeError('Invalid metadata for a RUWAC release asset.')
        assets[name] = (url, asset['size'], digest[7:])
    return assets


def latest_debian_release():
    release, tag = stable_linux_release()
    package = 'ruwac_' + tag[1:] + '-1_amd64.deb'
    limits = {package: 32 * 1024 * 1024, package + '.sha256': 1_024, package + '.sigstore.json': 256 * 1024}
    assets = verified_release_assets(release, tag, limits)
    review = dict(tag=tag, commit=release_commit(tag), digest=assets[package][2])
    return review, package, assets


def verify_package_provenance(archive, bundle, review, directory):
    verifier = shutil.which('gh')
    if not verifier:
        raise RuntimeError('GitHub CLI with attestation verification is required on this host.')
    configuration = directory / 'verifier-config'
    configuration.mkdir(mode=0o700)
    env = {key: value for key, value in os.environ.items()
           if key not in {'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
                          'GH_HOST', 'GH_REPO', 'GH_DEBUG'}}
    env.update(GH_CONFIG_DIR=str(configuration), GH_PROMPT_DISABLED='1')
    require_package_success([verifier, 'attestation', 'verify', str(archive), '--bundle', str(bundle),
                             '--repo', RELEASE_REPO, '--signer-workflow', RELEASE_WORKFLOW, '--source-ref',
                             'refs/tags/' + review['tag'], '--source-digest', review['commit'], '--deny-self-hosted-runners'],
                            'The RUWAC package failed GitHub provenance verification.', 65, env=env)


def debian_package_operation(operation, reviewed, current):
    prerequisite = debian_requirements()
    if prerequisite:
        if operation != 'inspect':
            raise RuntimeError(prerequisite)
        return dict(supported=False, installed=current is not None, managed=False, reason=prerequisite)
    installed = installed_debian_version()
    if installed and current != '/usr/bin/ruwac':
        raise RuntimeError('The installed Debian package does not match the selected RUWAC executable. Check the host before continuing.')
    if current and not installed:
        explanation = 'An unmanaged RUWAC executable is active. Review its installation on the host before changing packages.'
        if operation != 'inspect':
            raise RuntimeError(explanation)
        return dict(supported=False, installed=True, managed=False, reason=explanation)
    if operation != 'inspect' and (operation == 'install') == (installed is not None):
        raise RuntimeError('The installed RUWAC package changed. Check again before continuing.')
    approval, name, assets = latest_debian_release()
    if operation == 'inspect':
        return dict(supported=True, installed=installed is not None, managed=installed is not None, debian=approval)
    if reviewed != approval:
        raise RuntimeError('The published RUWAC package changed. Review the current release before installing it.')
    expected_version = approval['tag'][1:] + '-1'
    if installed == expected_version:
        return dict(status='The verified RUWAC Debian package version is already installed.', changed=False)
    if installed and package_run(['/usr/bin/dpkg', '--compare-versions', installed, 'gt', expected_version], 12).returncode == 0:
        raise RuntimeError('A newer RUWAC package is already installed. No downgrade was performed.')
    with tempfile.TemporaryDirectory(prefix='ruwac-debian-') as scratch:
        directory = Path(scratch)
        for filename, (url, size, digest) in assets.items():
            data = release_bytes(url, size)
            if len(data) != size or hashlib.sha256(data).hexdigest() != digest:
                raise RuntimeError('A RUWAC release asset failed its GitHub checksum.')
            (directory / filename).write_bytes(data)
        checksum = (directory / (name + '.sha256')).read_text().strip().split()
        if checksum != [approval['digest'], name] and checksum != [approval['digest'], '*' + name]:
            raise RuntimeError('The published Debian checksum does not match the reviewed package.')
        archive = directory / name
        verify_package_provenance(archive, directory / (name + '.sigstore.json'), approval, directory)
        for field, expected in (('Package', 'ruwac'), ('Version', expected_version), ('Architecture', 'amd64')):
            actual = require_package_success(['/usr/bin/dpkg-deb', '--field', str(archive), field],
                                             'Could not verify Debian package metadata.', 12).stdout.decode().strip()
            if actual != expected:
                raise RuntimeError('The Debian package metadata differs from the reviewed release.')
        if installed_debian_version() != installed or default_binary() != current:
            raise RuntimeError('The host’s RUWAC installation changed during review. Check again before continuing.')
        sudo = ['/usr/bin/sudo', '-n', '--'] if os.geteuid() else []
        options = ['--only-upgrade'] if installed is not None else []
        require_package_success(sudo + ['/usr/bin/apt-get', '-y', '--no-install-recommends', *options, 'install', str(archive)],
                                'APT could not install the verified package under this SSH account.', 160)
        if installed_debian_version() != expected_version:
            raise RuntimeError('Could not confirm the installed RUWAC Debian package version. Check the host before trying again.')
    return dict(status='Installed verified RUWAC Debian package ' + expected_version + '.', changed=True)


MAX_TESTING_BUNDLE = 128 * 1024 * 1024
MAX_TESTING_EXPANSION = 256 * 1024 * 1024


SOURCE_BUILD_SECONDS = 1800
SOURCE_BUILD_TOOLS = ('git', 'cargo', 'cc', 'pkg-config')


def user_package_deliveries(current, prefix):
    if (os.geteuid() == 0 or sys.version_info < (3, 12) or platform.system() != 'Linux'
            or distribution_install() or (current is not None and current != str(prefix / 'bin/ruwac'))):
        return ()
    architecture = platform.machine()
    if architecture not in ('x86_64', 'aarch64'):
        return ()
    try:
        values = dict(line.split('=', 1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
        if (values.get('ID', '').strip('"'), values.get('VERSION_ID', '').strip('"')) != ('fedora', '44'):
            return ()
    except (OSError, ValueError):
        return ()
    deliveries = []
    if architecture == 'x86_64' and shutil.which('gh'):
        deliveries.append('testing-bundle')
    if all(shutil.which(tool) for tool in SOURCE_BUILD_TOOLS):
        deliveries.append('source-build')
    return tuple(deliveries)


def user_directory(path, *, create=False):
    if create:
        path.mkdir(mode=0o700, exist_ok=True)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise RuntimeError('An existing per-user RUWAC directory is unsafe. Check it on the host.')


def file_digest(path):
    digest = hashlib.sha256()
    with path.open('rb') as data:
        for chunk in iter(lambda: data.read(64 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def installed_user_package(prefix, current, expected_commit=None):
    base = prefix / 'lib/ruwac'
    commands = prefix / 'bin'
    for folder in (prefix, commands, prefix / 'lib', base, base / 'releases'):
        user_directory(folder)
    link = base / 'current'
    if current is None and not link.exists() and not link.is_symlink() and not (commands / 'ruwac').is_symlink():
        if (commands / 'ruwac-desktop').exists() or (commands / 'ruwac-desktop').is_symlink():
            raise RuntimeError('An existing per-user desktop path has no reviewed RUWAC installation.')
        return None, False
    if current != str(commands / 'ruwac') or not link.is_symlink():
        raise RuntimeError('The selected executable is not an owned RUWAC per-user installation.')
    target = str(link.readlink())
    if not target.startswith('releases/') or not RELEASE_TAG.fullmatch('v' + target.removeprefix('releases/')):
        raise RuntimeError('The RUWAC current-release link is invalid.')
    version = target.removeprefix('releases/')
    folder = base / target
    user_directory(folder)
    receipt = folder / 'installation.json'
    info = receipt.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077 or info.st_size > 8192:
        raise RuntimeError('The RUWAC installation receipt could not be verified.')
    manifest = json.loads(receipt.read_text())
    if not isinstance(manifest, dict):
        raise RuntimeError('The per-user RUWAC installation receipt is unrecognized.')
    artifacts = manifest.get('artifacts')
    if (manifest.get('version') != version or manifest.get('dirty') is not False
            or not COMMIT.fullmatch(manifest.get('source_commit') or '')
            or (expected_commit is not None and manifest.get('source_commit') != expected_commit)
            or not isinstance(artifacts, dict) or set(artifacts) not in ({'ruwac'}, {'ruwac', 'ruwac-desktop'})):
        raise RuntimeError('The per-user RUWAC installation receipt is unrecognized.')
    for name, sha in artifacts.items():
        binary = folder / name
        command = commands / name
        info = binary.lstat()
        if (not command.is_symlink() or str(command.readlink()) != '../lib/ruwac/current/' + name
                or not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022
                or info.st_size > MAX_TESTING_BUNDLE or not isinstance(sha, str) or not DIGEST.fullmatch(sha)
                or file_digest(binary) != sha):
            raise RuntimeError('An installed RUWAC command differs from its receipt.')
    desktop = 'ruwac-desktop' in artifacts
    if not desktop and ((commands / 'ruwac-desktop').exists() or (commands / 'ruwac-desktop').is_symlink()):
        raise RuntimeError('An existing desktop path differs from the RUWAC receipt.')
    return version, desktop


def per_user_release(installed, desktop, deliveries):
    release, tag = stable_linux_release()
    version = tag[1:]
    commit = release_commit(tag)
    name = 'ruwac-' + version + '-fedora44-x86_64-testing.tar.gz'
    packages = [name, 'ruwac-' + version + '-1.fc44.x86_64.rpm',
                'ruwac-desktop-' + version + '-1.fc44.x86_64.rpm']
    limits = {item: MAX_TESTING_BUNDLE for item in packages}
    limits.update({item + '.sigstore.json': 1024 * 1024 for item in packages})
    delivery = deliveries[0]
    assets = {}
    if delivery == 'testing-bundle':
        published = release.get('assets')
        if not isinstance(published, list) or any(
                not isinstance(asset, dict) or not isinstance(asset.get('name'), str) for asset in published):
            raise RuntimeError('Invalid metadata for RUWAC release assets.')
        if any(asset['name'] in limits for asset in published):
            assets = verified_release_assets(release, tag, limits)
        elif 'source-build' in deliveries:
            delivery = 'source-build'
        else:
            raise RuntimeError('The stable RUWAC release has no Fedora testing bundle and this host lacks source build tools.')
    runs = api_object('/actions/runs?head_sha=' + commit + '&event=push&per_page=100').get('workflow_runs', [])
    matching = [run['id'] for run in runs if run.get('head_sha') == commit and run.get('head_branch') == 'main'
                and run.get('path') == '.github/workflows/quality.yml' and type(run.get('id')) is int]
    if not matching:
        raise RuntimeError('The exact release commit has no completed quality and privacy verification.')
    jobs = api_object('/actions/runs/' + str(max(matching)) + '/jobs?per_page=100').get('jobs', [])
    for job in ('quality', 'privacy'):
        if [value.get('conclusion') for value in jobs if value.get('name') == job] != ['success']:
            raise RuntimeError('The exact release commit has no completed quality and privacy verification.')
    review = dict(tag=tag, commit=commit, installed=installed, desktop=desktop)
    if delivery == 'source-build':
        review['delivery'] = delivery
    else:
        review['digest'] = assets[name][2]
    return review, name, assets


def download_release_asset(asset, destination):
    url, size, digest = asset
    request = urllib.request.Request(url, headers={'User-Agent': 'RUWAC-package-review'})
    opener = urllib.request.build_opener(ReleaseRedirect())
    count = 0
    sha = hashlib.sha256()
    with opener.open(request, timeout=16) as response, destination.open('xb') as output:
        deadline = time.monotonic() + 100
        while chunk := response.read(64 * 1024):
            count += len(chunk)
            if count > size or time.monotonic() > deadline:
                raise RuntimeError('The RUWAC release asset exceeded its declared size or time limit.')
            sha.update(chunk)
            output.write(chunk)
    if count != size or sha.hexdigest() != digest:
        raise RuntimeError('A RUWAC release asset failed its GitHub checksum.')


class BoundedTestingArchive:
    def __init__(self, stream):
        self.stream, self.count = stream, 0

    def read(self, size=-1):
        block = self.stream.read(min(size if size >= 0 else 65536, 65536))
        self.count += len(block)
        if self.count > MAX_TESTING_EXPANSION:
            raise RuntimeError('The expanded RUWAC testing archive exceeds its size limit.')
        return block


def unpack_user_bundle(archive, directory, name, review):
    root_name = name.removesuffix('.tar.gz')
    names = set()
    total = 0
    with gzip.open(archive, 'rb') as stream, tarfile.open(fileobj=BoundedTestingArchive(stream), mode='r|') as bundle:
        for member in bundle:
            parts = member.name.split('/')
            total += member.size
            if (len(names) >= 2000 or len(member.name) > 1024 or member.name in names
                    or parts[0] != root_name or any(part in ('', '.', '..') for part in parts)
                    or '\\' in member.name or member.type not in (tarfile.DIRTYPE, tarfile.REGTYPE, tarfile.AREGTYPE)
                    or member.size < 0 or member.size > MAX_TESTING_BUNDLE or total > MAX_TESTING_EXPANSION):
                raise RuntimeError('Unsafe RUWAC testing archive entry.')
            names.add(member.name)
            destination = directory.joinpath(*parts)
            if member.isdir():
                destination.mkdir(mode=0o700, parents=True, exist_ok=True)
            else:
                destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                with bundle.extractfile(member) as data, destination.open('xb') as output:
                    shutil.copyfileobj(data, output, length=64 * 1024)
                destination.chmod(0o700 if member.mode & 0o100 else 0o600)
    root = directory / root_name
    manifest = root / 'bundle.json'
    installer = root / 'install-user.py'
    if not installer.is_file() or not manifest.is_file() or manifest.stat().st_size > 1024 * 1024:
        raise RuntimeError('The RUWAC testing bundle lacks its manifest or installer.')
    metadata = json.loads(manifest.read_text())
    expected = dict(schema=1, kind='fedora-testing-bundle', version=review['tag'][1:], source_commit=review['commit'],
                    distribution='fedora', distribution_version='44', architecture='x86_64',
                    security_qualified=False, known_advisories=['RUSTSEC-2023-0071'])
    if not isinstance(metadata, dict) or any(metadata.get(key) != value for key, value in expected.items()):
        raise RuntimeError('The RUWAC testing bundle differs from the reviewed release or qualification.')
    return root


@contextmanager
def user_update_lock():
    # Match the Linux updater lock so it cannot change the active release during installation.
    cache_home = Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache')
    if not cache_home.is_absolute():
        raise RuntimeError('The RUWAC update cache has an invalid location.')
    folders = (cache_home, cache_home / 'RUWAC', cache_home / 'RUWAC/updates')
    for folder in folders:
        user_directory(folder, create=not (folder.exists() or folder.is_symlink()))
    fd = os.open(folders[-1] / '.update.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or info.st_mode & 0o077:
            raise RuntimeError('The RUWAC update lock is unsafe.')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('Another RUWAC update is active. Check the host before continuing.') from None
        yield folders[-1]
    finally:
        os.close(fd)


def source_environment(directory):
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(('GIT_', 'CARGO_', 'RUST', 'GH_', 'GITHUB_', 'SSH_'))
           and key not in {'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS'}}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT='0',
               GIT_ALLOW_PROTOCOL='https', CARGO_HOME=str(directory / 'cargo'),
               CARGO_TARGET_DIR=str(directory / 'target'), CARGO_BUILD_JOBS='2')
    return env


def run_source_build(command, root, env, timeout):
    message = 'Could not build the reviewed RUWAC source with Cargo. Check the build tools on the host.'
    with subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True) as build:
        try:
            status = build.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(build.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            build.wait()
            raise RuntimeError('The reviewed RUWAC source build timed out.') from None
    if status:
        raise RuntimeError(message)


def build_user_source(directory, review):
    # Reuse Linux's pinned-release checkout contract without reading this account's Git configuration.
    root = directory / 'source'
    env = source_environment(directory)
    git = ['git', '-c', 'core.hooksPath=/dev/null', '-C', str(root)]
    message = 'Could not fetch the reviewed RUWAC source from GitHub.'
    require_package_success(['git', '-c', 'init.templateDir=', 'init', str(root)], message, 20, env=env)
    require_package_success(git + ['fetch', '--depth=1', 'https://github.com/' + RELEASE_REPO + '.git',
                                   'refs/tags/' + review['tag']], message, 120, env=env)
    commit = require_package_success(git + ['rev-parse', 'FETCH_HEAD^{commit}'], message, 15,
                                     env=env).stdout.decode('ascii').strip()
    if commit != review['commit']:
        raise RuntimeError('The RUWAC source tag changed during checkout. Review it again.')
    require_package_success(git + ['checkout', '--detach', commit], message, 35, env=env)
    import tomllib
    manifests = ('ruwac/Cargo.toml', 'ruwac/desktop/Cargo.toml')
    for manifest in manifests:
        data = tomllib.loads((root / manifest).read_text())
        package = data.get('workspace', {}).get('package', data.get('package', {}))
        if package.get('version') != review['tag'][1:]:
            raise RuntimeError('The RUWAC source version differs from the reviewed tag.')
    if review['desktop']:
        require_package_success(['pkg-config', '--exists', 'gtk4', 'libadwaita-1', 'openssl',
                                 'sqlite3', 'webkitgtk-6.0'],
                                'The host lacks build dependencies for its existing RUWAC desktop component.',
                                20, env=env)
    deadline = time.monotonic() + SOURCE_BUILD_SECONDS
    for manifest in manifests if review['desktop'] else manifests[:1]:
        run_source_build(['cargo', 'build', '--release', '--locked', '--manifest-path', manifest],
                         root, env, max(1, deadline - time.monotonic()))
    dirty = require_package_success(git + ['status', '--porcelain', '--untracked-files=no'],
                                    'Could not verify the RUWAC source tree after its build.', 20, env=env)
    if dirty.stdout.strip():
        raise RuntimeError('Reviewed RUWAC source files changed during the build.')
    return root, directory / 'target', env


def per_user_operation(operation, approved, current, prefix):
    deliveries = user_package_deliveries(current, prefix)
    if not deliveries:
        raise RuntimeError('Per-user maintenance requires Fedora 44, Python 3.12 or later and either GitHub CLI on '
                           'x86-64 or the native source build tools. Use a non-root account without another active installation.')
    installed, desktop = installed_user_package(prefix, current)
    review, name, assets = per_user_release(installed, desktop, deliveries)
    if operation == 'inspect-user':
        return dict(supported=True, installed=installed is not None, managed=installed is not None, user=review)
    if approved != review or (operation == 'install') != (installed is None):
        raise RuntimeError('The per-user release or active installation changed. Review it again.')
    expected_version = review['tag'][1:]
    if installed == expected_version:
        installed_user_package(prefix, current, expected_commit=review['commit'])
        return dict(status='The verified per-user RUWAC release is current.', changed=False)
    if installed and tuple(map(int, installed.split('.'))) > tuple(map(int, expected_version.split('.'))):
        raise RuntimeError('A newer user installation is already active. No downgrade was performed.')
    delivery = review.get('delivery', 'testing-bundle')
    with ExitStack() as preparation:
        if delivery == 'testing-bundle':
            directory = Path(preparation.enter_context(tempfile.TemporaryDirectory(prefix='ruwac-user-package-')))
            archive = directory / name
            attestation = directory / (name + '.sigstore.json')
            download_release_asset(assets[name], archive)
            download_release_asset(assets[attestation.name], attestation)
            verify_package_provenance(archive, attestation, review, directory)
            bundle = unpack_user_bundle(archive, directory, name, review)
        cache = preparation.enter_context(user_update_lock())
        target = None
        env = None
        if delivery == 'source-build':
            # Keeping build files in the user's update cache avoids depending on the host's /tmp size.
            directory = Path(preparation.enter_context(tempfile.TemporaryDirectory(prefix='source-', dir=cache)))
            bundle, target, env = build_user_source(directory, review)
        current = default_binary()
        if (delivery not in user_package_deliveries(current, prefix)
                or installed_user_package(prefix, current) != (installed, desktop)):
            raise RuntimeError('The host’s per-user RUWAC installation changed during review.')
        installer_path = bundle / ('install-user.py' if target is None else 'scripts/install-user.py')
        installer = [sys.executable, str(installer_path), '--build-root', str(bundle), '--prefix', str(prefix)]
        if target is not None:
            installer.extend(['--target-dir', str(target)])
        if desktop:
            installer.append('--desktop')
        require_package_success(installer, 'The verified per-user installer did not confirm completion. Check the host before retrying.',
                                120, env=env)
        if installed_user_package(prefix, default_binary(), review['commit']) != (expected_version, desktop):
            raise RuntimeError('Could not confirm the reviewed per-user installation after installation.')
    return dict(status='Installed verified per-user RUWAC ' + expected_version + '. Running terminals keep their engine.', changed=True)


def package_operation(operation, reviewed=None, fedora=None, user=None):
    current = default_binary()
    prefix = Path.home() / '.local'
    if operation == 'inspect-fedora':
        return check_fedora_updates(current)
    if operation == 'inspect-user' or user is not None:
        return per_user_operation(operation, user, current, prefix)
    if current == str(prefix / 'bin/ruwac') and user_package_deliveries(current, prefix):
        if operation != 'inspect':
            raise RuntimeError('Review the per-user installation before making changes.')
        return dict(supported=False, installed=True, managed=True, per_user_available=True)
    if fedora is not None:
        if operation != 'maintain':
            raise RuntimeError('The host no longer supports the reviewed Fedora package operation.')
        return run_reviewed_fedora_update(current, fedora)
    if debian_qualified():
        return debian_package_operation(operation, reviewed, current)
    if reviewed is not None:
        raise RuntimeError('The host no longer supports the reviewed Debian delivery.')
    if operation == "inspect":
        per_user = bool(user_package_deliveries(current, prefix))
        managed = distribution_install()
        update = inspect_fedora_updater(current) if managed else None
        try:
            supported = update is not None or fedora_copr_supported()
        except RuntimeError as error:
            if not per_user:
                raise
            return dict(supported=False, installed=current is not None, managed=False,
                        reason=str(error), per_user_available=True)
        status = dict(supported=supported, installed=current is not None, managed=managed)
        if per_user:
            status['per_user_available'] = True
        if update is not None:
            status['fedora'] = update
            status['fedora_can_check_updates'] = supports_fedora_update_check(update)
        return status
    if not fedora_copr_supported():
        raise RuntimeError("The shared Fedora COPR does not support this machine.")
    if operation == "install" and current:
        raise RuntimeError("RUWAC is already installed. Review maintenance instead.")
    if operation == "maintain" and not current:
        raise RuntimeError("No current RUWAC installation was found. Review installation instead.")
    outcome = copr_setup(current)
    if not outcome:
        raise RuntimeError("The shared Fedora COPR does not support this machine.")
    return outcome


def main():
    wire = sys.stdin.buffer.read(2049)
    if len(wire) > 2048:
        raise ValueError("Request exceeds its size limit")
    request = json.loads(wire)
    if not isinstance(request, dict) or set(request) not in ({"id", "operation"}, {"id", "operation", "debian"}, {"id", "operation", "fedora"}, {"id", "operation", "user"}) or str(UUID(request["id"])) != request["id"]:
        raise ValueError("Invalid package request")
    operation = request["operation"]
    if operation not in {"inspect", "inspect-fedora", "inspect-user", "install", "maintain"}:
        raise ValueError("Invalid package operation")
    reviewed = request.get("debian")
    if "debian" in request:
        if (operation not in {"install", "maintain"} or not isinstance(reviewed, dict) or set(reviewed) != {"tag", "commit", "digest"}
                or not all(isinstance(value, str) for value in reviewed.values())
                or not RELEASE_TAG.fullmatch(reviewed["tag"]) or not COMMIT.fullmatch(reviewed["commit"])
                or not DIGEST.fullmatch(reviewed["digest"])):
            raise ValueError("Invalid Debian review")
    fedora = request.get("fedora")
    if "fedora" in request:
        if (operation != "maintain" or not isinstance(fedora, dict) or set(fedora) != {"installed"}
                or not isinstance(fedora["installed"], str) or not FEDORA_RPM.fullmatch(fedora["installed"])):
            raise ValueError("Invalid Fedora review")
    user = request.get("user")
    if "user" in request:
        fields = {"tag", "commit", "installed", "desktop"}
        if (operation not in {"install", "maintain"} or not isinstance(user, dict)
                or set(user) not in (fields | {"digest"}, fields | {"delivery"})
                or not all(isinstance(user[key], str) for key in ("tag", "commit"))
                or not RELEASE_TAG.fullmatch(user["tag"]) or not COMMIT.fullmatch(user["commit"])
                or type(user["desktop"]) is not bool
                or ("digest" in user and (not isinstance(user["digest"], str) or not DIGEST.fullmatch(user["digest"])))
                or ("delivery" in user and user["delivery"] != "source-build")
                or (user["installed"] is not None and (not isinstance(user["installed"], str)
                    or not RELEASE_TAG.fullmatch("v" + user["installed"])))):
            raise ValueError("Invalid per-user package review")
    response = dict(id=request["id"])
    try:
        response["result"] = package_operation(operation, reviewed, fedora, user)
    except RuntimeError as error:
        response["issue"] = str(error)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        response["issue"] = "Could not verify the package operation. Check the host before continuing."
    print(json.dumps(response, ensure_ascii=True))


if __name__ == "__main__":
    main()

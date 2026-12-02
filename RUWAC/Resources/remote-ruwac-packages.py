"""Maintain the shared Fedora RUWAC packages for a reviewed SSH account."""
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from uuid import UUID

COPR_PROJECT='zvegelj/apps'
COPR_REPO='copr:copr.fedorainfracloud.org:zvegelj:apps'
LEGACY_COPR_PROJECT='zvegelj/ruwac'
LEGACY_COPR_REPO='copr:copr.fedorainfracloud.org:zvegelj:ruwac'
STRICT_COPR=['--repo='+COPR_REPO,'--setopt='+COPR_REPO+'.skip_if_unavailable=0']
FEDORA_REPOS={'fedora','updates','rawhide'}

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

def fedora_copr_supported():
    if not shutil.which('dnf'):return False
    try:
        release=dict(line.split('=',1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
        version=release.get('VERSION_ID','').strip('"')
        arch=platform.machine()
        rawhide=any(release.get(key,'').strip('"').lower()=='rawhide'
                    for key in ('VERSION_ID','VERSION_CODENAME','VARIANT_ID'))
        if release.get('ID','').strip('"')!='fedora' or arch!='x86_64':return False
        if not rawhide and not re.fullmatch(r'[0-9]{1,3}',version):return False
        chroot='fedora-'+('rawhide' if rawhide else version)+'-'+arch
        url='https://download.copr.fedorainfracloud.org/results/'+COPR_PROJECT+'/'+chroot+'/repodata/repomd.xml'
        with urllib.request.urlopen(urllib.request.Request(url,method='HEAD'),timeout=8) as response:
            return response.status==200
    except urllib.error.HTTPError as error:
        if error.code==404:return False
        raise RuntimeError('COPR repository availability could not be checked; retry when online') from None
    except (OSError,ValueError):raise RuntimeError('COPR repository availability could not be checked; retry when online') from None

def package_run(args,timeout=120):
    return subprocess.run(args,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=timeout)

def require_package_success(args, message, timeout=120):
    result=package_run(args,timeout)
    if result.returncode:raise RuntimeError(message)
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
        if managed and shared and not legacy and package_run(['systemctl','is-enabled','--quiet','ruwac-package-update.timer'],15).returncode==0:
            return {'status':'Automatic RUWAC package updates are enabled on this machine.','changed':False}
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


def package_operation(operation):
    current = default_binary()
    if operation == "inspect":
        supported = fedora_copr_supported()
        return dict(supported=supported, installed=current is not None, managed=distribution_install())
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
    if set(request) != {"id", "operation"} or str(UUID(request["id"])) != request["id"]:
        raise ValueError("Invalid package request")
    operation = request["operation"]
    if operation not in {"inspect", "install", "maintain"}:
        raise ValueError("Invalid package operation")
    response = dict(id=request["id"])
    try:
        response["result"] = package_operation(operation)
    except RuntimeError as error:
        response["issue"] = str(error)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        response["issue"] = "Could not verify the package operation. Check the host before continuing."
    print(json.dumps(response, ensure_ascii=True))


if __name__ == "__main__":
    main()

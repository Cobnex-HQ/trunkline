#!/usr/bin/env python3
"""Local Personal Team refresh for a pinned Trunkline workspace. Requires macOS and Xcode."""
import argparse
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
HOME = Path.home()
# The transport linker flags expect a source path without spaces.
BASE = HOME / 'Library/com.trunkline.refresh-ios'
LABEL = 'com.trunkline.refresh-ios'
AGENT = HOME / 'Library/LaunchAgents' / (LABEL + '.plist')
BUNDLE = 'com.trunkline.ios'
DAY = 86400
ENV = dict(os.environ, PATH='/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:' + str(HOME / '.cargo/bin'))


def snapshot(target):
    # Never execute new checkout edits or install development changes on a timer.
    ignore = shutil.ignore_patterns('.git', 'Kotlin', '.build', 'Private', 'xcuserdata', 'target',
                                    '__pycache__', '*.xcuserstate', '.swiftpm', 'node_modules')
    for name in ('Apps', 'Engines', 'Packages/Core', 'Packages/Transport', 'Dependencies',
                 'Vendor', 'Licenses', 'Trunkline.xcodeproj'):
        shutil.copytree(ROOT / name, target / name, ignore=ignore, symlinks=True)
    for name in ('LICENSE', 'docs/THIRD_PARTY.md', 'Scripts/build-p2p-probe.sh',
                 'Scripts/bundle-notices.py', 'Config/Build.xcconfig', 'Config/Local.xcconfig',
                 'Config/Toolchain.xcconfig'):
        (target / name).parent.mkdir(parents=True, exist_ok=True)
        if name == 'Config/Toolchain.xcconfig' and not (ROOT / name).exists():
            continue
        shutil.copy2(ROOT / name, target / name)


def device_info(args, timeout=25):
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / 'result.json'
        result = subprocess.run(['/usr/bin/xcrun', 'devicectl', *args, '--timeout', str(timeout),
                                 '--json-output', str(out)], capture_output=True, env=ENV, timeout=timeout+15)
        if result.returncode:
            if b'locked' in result.stderr.lower():
                raise RuntimeError('Device locked. Unlock it near this Mac for the next retry.')
            raise RuntimeError('Device unavailable. Check Wi-Fi, pairing and Developer Mode.')
        return json.loads(out.read_text())['result']


def devices():
    result = {}
    for device in device_info(['list', 'devices'])['devices']:
        hw = device['hardwareProperties']
        kind = hw.get('deviceType')
        if (hw.get('reality') == 'physical' and kind in ('iPad', 'iPhone')
                and device['connectionProperties'].get('pairingState') == 'paired' and hw.get('udid')):
            result[hw['udid']] = kind
    return result


def team_id(source):
    config = (source / 'Config/Local.xcconfig').read_text()
    match = re.search(r'^\s*DEVELOPMENT_TEAM\s*=\s*([A-Z0-9]{10})\s*$', config, re.M)
    if not match:
        raise RuntimeError('Set DEVELOPMENT_TEAM in Config/Local.xcconfig.')
    return match[1]


def expiration(profile, team, udid):
    entitlements = profile['Entitlements']
    if (profile.get('TeamIdentifier') != [team] or
            entitlements.get('application-identifier') != team + '.' + BUNDLE or
            not entitlements.get('get-task-allow') or not profile.get('LocalProvision') or
            udid not in profile.get('ProvisionedDevices', [])):
        raise RuntimeError('Wrong team, application, signing type or device. Installation skipped.')
    return int(profile['ExpirationDate'].replace(tzinfo=dt.timezone.utc).timestamp())


def verify(app, team, udid):
    if plistlib.loads((app / 'Info.plist').read_bytes())['CFBundleIdentifier'] != BUNDLE:
        raise RuntimeError('Unexpected bundle ID.')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    profile = subprocess.check_output(['/usr/bin/security', 'cms', '-D', '-i', str(app / 'embedded.mobileprovision')])
    return expiration(plistlib.loads(profile), team, udid)


def build(source, derived, udid, log):
    args = ['/usr/bin/xcodebuild', '-project', 'Trunkline.xcodeproj', '-scheme', 'Trunkline',
            '-configuration', 'Debug', '-destination', 'platform=iOS,id=' + udid,
            '-destination-timeout', '30', '-derivedDataPath', str(derived),
            '-allowProvisioningUpdates', 'CODE_SIGN_STYLE=Automatic', 'build']
    with log.open('w') as output:
        result = subprocess.run(args, cwd=source, env=ENV, stdout=output, stderr=subprocess.STDOUT, timeout=1800)
    if result.returncode:
        with log.open('rb') as diagnostics:
            diagnostics.seek(max(0, log.stat().st_size - 8192))
            if b'needs to be unlocked' in diagnostics.read():
                raise RuntimeError('Xcode needs the device unlocked. Keep it nearby for the next retry.')
        raise RuntimeError('Xcode build failed. Check signing in Xcode and the private build log.')
    app = derived / 'Build/Products/Debug-iphoneos/Trunkline.app'
    return app, verify(app, team_id(source), udid)


def save(path, value):
    pending = path.with_suffix('.tmp')
    pending.write_text(json.dumps(value, indent=2) + '\n')
    pending.replace(path)


def check_installed(udid):
    apps = device_info(['device', 'info', 'apps', '--device', udid, '--bundle-id', BUNDLE])['apps']
    if len(apps) != 1 or apps[0].get('bundleIdentifier') != BUNDLE or not apps[0].get('builtByDeveloper'):
        raise RuntimeError('No development copy of Trunkline found. Skipping this device.')
    return apps[0]


def due(record, now):
    return record.get('expires', 0) <= now + 2 * DAY and record.get('retry', 0) <= now


def refresh(udid, record, source, now):
    installed = check_installed(udid)
    kind = record['kind']
    # Use Xcode's automatic provisioning, with one destination at a time.
    # Some Personal Teams receive different profiles for each of their devices.
    app, end = build(source, BASE / 'derived', udid, BASE / (kind + '.log'))
    if end <= max(time.time() + 1800, record.get('expires', 0)):
        record['retry'] = now + 4 * 3600
        raise RuntimeError('Xcode did not extend the profile. Will check again in four hours.')
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    def matches(app_info):
        return (app_info.get('version'), app_info.get('bundleVersion')) == (
            info['CFBundleShortVersionString'], info['CFBundleVersion'])

    # The user can change or delete the app during a long provisioning build.
    if not matches(installed) or not matches(check_installed(udid)):
        raise RuntimeError('Version changed. Refresh the source snapshot before replacing this app.')
    device_info(['device', 'install', 'app', '--device', udid, str(app)], timeout=150)
    if not matches(check_installed(udid)):
        raise RuntimeError('Unexpected installed version. Refresh could not be confirmed.')
    record.update(expires=end, installed=int(time.time()), retry=0, status='Installed and signed')


def show(state):
    for record in state['devices'].values():
        expiry = record.get('expires')
        when = dt.datetime.fromtimestamp(expiry).strftime('%d %b %Y %H:%M') if expiry else 'unconfirmed'
        print(f"{record['kind']} | last installed profile expires {when} | {record['status']}")


def run(state, manual=False):
    now = int(time.time())
    for udid, record in state['devices'].items():
        if not manual and not due(record, now):
            continue
        try:
            refresh(udid, record, BASE / state['source'], now)
        except RuntimeError as error:
            record['status'] = str(error)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError, plistlib.InvalidFileException) as error:
            record['status'] = f'{type(error).__name__} during verification or deployment. Will retry.'
        if (record.get('status') != 'Installed and signed' and record.get('expires', 0) <= now + DAY
                and now >= record.get('notifyAfter', 0)):
            # Fixed strings only. Never interpolate device names or build output into AppleScript.
            message = 'Open Trunkline Refresh on this Mac to check the last update.'
            title = 'Trunkline iPad refresh' if record['kind'] == 'iPad' else 'Trunkline iPhone refresh'
            subprocess.run(['/usr/bin/osascript', '-e', f'display notification "{message}" with title "{title}"'],
                           capture_output=True)
            record['notifyAfter'] = now + 12 * 3600
        save(BASE / 'state.json', state)
    show(state)


def agent_plist():
    return {'Label': LABEL, 'ProgramArguments': ['/usr/bin/python3', str(BASE / 'refresh_ios.py'), 'run'],
            'StartInterval': 3600, 'RunAtLoad': True, 'ProcessType': 'Background',
            'LimitLoadToSessionType': 'Aqua', 'WorkingDirectory': str(BASE)}


def stop():
    domain = f'gui/{os.getuid()}'
    service = domain + '/' + LABEL
    if subprocess.run(['launchctl', 'print', service], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode == 0:
        subprocess.run(['launchctl', 'bootout', service], check=True)
    AGENT.unlink(missing_ok=True)


def enable(kinds):
    found = devices()
    selected = {}
    for kind in kinds:
        matches = [uid for uid, family in found.items() if family == kind]
        if len(matches) != 1:
            raise SystemExit(f'Expected one paired physical {kind}, found {len(matches)}. No change made.')
        selected[matches[0]] = dict(kind=kind, status='Waiting for first refresh')
    source = Path(tempfile.mkdtemp(prefix='source-', dir=BASE))
    snapshot(source)
    team_id(source)
    stop()
    shutil.copyfile(__file__, BASE / 'refresh_ios.py')
    save(BASE / 'state.json', dict(source=source.name, devices=selected))
    AGENT.parent.mkdir(exist_ok=True)
    AGENT.write_bytes(plistlib.dumps(agent_plist()))


def main():
    global ROOT
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['enable', 'status', 'run', 'now', 'disable'])
    parser.add_argument('--devices', nargs='+', choices=['iPad', 'iPhone'])
    parser.add_argument('--source', type=Path)
    args = parser.parse_args()
    if args.command == 'enable' and args.source:
        ROOT = args.source.resolve()
    BASE.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.command == 'status':
        path = BASE / 'state.json'
        print('Enabled' if AGENT.exists() else 'Disabled')
        if path.exists():
            show(json.loads(path.read_text()))
        return
    if args.command == 'disable':
        stop()
        print('Background refresh disabled. Installed apps and local build files retained.')
        return
    with (BASE / 'lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit('A refresh is already running.')
        if args.command == 'enable':
            if not args.devices:
                parser.error('Select --devices iPad and/or iPhone.')
            enable(args.devices)
        else:
            if not AGENT.exists():
                raise SystemExit('Enable refresh first.')
            run(json.loads((BASE / 'state.json').read_text()), manual=args.command == 'now')
    # Release the lock before launchd starts its immediate first run.
    if args.command == 'enable':
        try:
            subprocess.run(['launchctl', 'bootstrap', f'gui/{os.getuid()}', str(AGENT)], check=True)
        except (OSError, subprocess.CalledProcessError) as error:
            AGENT.unlink(missing_ok=True)
            raise SystemExit('Could not start the refresh agent. Background refresh is disabled.') from error
        print('Hourly checks enabled. Run status to see results.')


if __name__ == '__main__':
    main()

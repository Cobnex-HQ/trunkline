from datetime import datetime
import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('refresh_ios', Path(__file__).resolve().parents[2] / 'Scripts/refresh_ios.py')
refresh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(refresh)


class IOSRefreshTests(unittest.TestCase):
    def test_profile_must_match_team_app_device_and_personal_signing(self):
        profile = dict(TeamIdentifier=['TEAM'], LocalProvision=True, ExpirationDate=datetime(2030, 1, 1),
                       ProvisionedDevices=['phone'], Entitlements={'get-task-allow': True,
                       'application-identifier': 'TEAM.com.trunkline.ios'})
        self.assertEqual(refresh.expiration(profile, 'TEAM', 'phone'), 1893456000)
        for changed in (dict(ProvisionedDevices=['tablet']), dict(TeamIdentifier=['OTHER']),
                        dict(LocalProvision=False), dict(Entitlements={'application-identifier': 'TEAM.other'})):
            with self.assertRaises(RuntimeError):
                refresh.expiration({**profile, **changed}, 'TEAM', 'phone')

    def test_refresh_window(self):
        self.assertFalse(refresh.due(dict(expires=3*refresh.DAY), 0))
        self.assertTrue(refresh.due(dict(expires=2*refresh.DAY), 0))
        self.assertTrue(refresh.due({}, 0))
        self.assertFalse(refresh.due(dict(retry=100), 99))

    def test_cache_hit_never_installs(self):
        record = dict(kind='iPhone', expires=100000)
        with patch.object(refresh, 'check_installed'), patch.object(refresh.time, 'time', return_value=10), \
                patch.object(refresh, 'build', return_value=(None, 100000)), patch.object(refresh, 'device_info') as send:
            with self.assertRaisesRegex(RuntimeError, 'did not extend'):
                refresh.refresh('phone', record, Path('.'), 10)
            self.assertEqual(record['retry'], 14410)
            send.assert_not_called()

    def test_locked_device_does_not_prevent_other_refresh_or_mark_success(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(refresh, 'BASE', Path(tmp)), \
                patch.object(refresh.time, 'time', return_value=100), patch.object(refresh, 'show'), \
                patch.object(refresh.subprocess, 'run'), patch.object(refresh, 'device_info') as send, \
                patch.object(refresh, 'build', return_value=(Path(tmp), 500000)), \
                patch.object(refresh, 'check_installed') as installed:
            installed.side_effect = [RuntimeError('Device locked')] + [dict(version='1', bundleVersion='3')] * 3
            (Path(tmp) / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleVersion='3', CFBundleShortVersionString='1')))
            state = dict(source='fixture', devices={'tablet': dict(kind='iPad'), 'phone': dict(kind='iPhone')})
            refresh.run(state)
            self.assertNotIn('expires', state['devices']['tablet'])
            self.assertEqual(state['devices']['phone']['expires'], 500000)
            send.assert_called_once_with(['device', 'install', 'app', '--device', 'phone', tmp], timeout=150)

    def test_scheduler_uses_pinned_copy_and_never_shells_out_to_checkout(self):
        args = refresh.agent_plist()['ProgramArguments']
        self.assertEqual(args, ['/usr/bin/python3', str(refresh.BASE / 'refresh_ios.py'), 'run'])
        self.assertNotIn(str(refresh.ROOT), str(args))

    def test_stale_snapshot_does_not_replace_new_version(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(refresh.time, 'time', return_value=10), \
                patch.object(refresh, 'check_installed', return_value=dict(version='2', bundleVersion='4')), \
                patch.object(refresh, 'build', return_value=(Path(tmp), 500000)), patch.object(refresh, 'device_info') as send:
            (Path(tmp) / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleVersion='3', CFBundleShortVersionString='1')))
            with self.assertRaisesRegex(RuntimeError, 'Version changed'):
                refresh.refresh('phone', dict(kind='iPhone'), Path(tmp), 10)
            send.assert_not_called()

    def test_job_does_not_reinstall_deleted_app(self):
        with patch.object(refresh, 'device_info', return_value={'apps': []}), patch.object(refresh, 'build') as build:
            with self.assertRaisesRegex(RuntimeError, 'No development copy'):
                refresh.refresh('tablet', dict(kind='iPad'), Path('.'), 10)
            build.assert_not_called()

    def test_only_paired_physical_devices_qualify(self):
        def fixture(udid, reality, pairing):
            return dict(hardwareProperties=dict(udid=udid, reality=reality, deviceType='iPhone'),
                        connectionProperties=dict(pairingState=pairing))
        values = [fixture('sim', 'simulator', 'paired'), fixture('public', 'physical', 'unpaired'),
                  fixture('my-device', 'physical', 'paired')]
        with patch.object(refresh, 'device_info', return_value=dict(devices=values)):
            self.assertEqual(refresh.devices(), {'my-device': 'iPhone'})

    def test_app_changed_during_build_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(refresh.time, 'time', return_value=10), \
                patch.object(refresh, 'build', return_value=(Path(tmp), 500000)), \
                patch.object(refresh, 'check_installed', side_effect=[
                    dict(version='1', bundleVersion='3'), dict(version='1', bundleVersion='4')]), \
                patch.object(refresh, 'device_info') as send:
            (Path(tmp) / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleVersion='3', CFBundleShortVersionString='1')))
            with self.assertRaisesRegex(RuntimeError, 'Version changed'):
                refresh.refresh('phone', dict(kind='iPhone'), Path(tmp), 10)
            send.assert_not_called()

    def test_failed_registration_never_reports_enabled(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(refresh, 'BASE', Path(tmp)), \
                patch.object(refresh, 'AGENT', Path(tmp) / 'agent.plist'), \
                patch.object(refresh, 'devices', return_value={'phone': 'iPhone'}), \
                patch.object(refresh, 'team_id', return_value='TEST'), patch.object(refresh, 'snapshot'), \
                patch.object(refresh, 'stop'), patch.object(refresh.sys, 'argv', ['refresh', 'enable', '--devices', 'iPhone']), \
                patch.object(refresh.subprocess, 'run', side_effect=refresh.subprocess.CalledProcessError(1,'launchctl')):
            old_mask = refresh.os.umask(0o077)
            try:
                with self.assertRaises((refresh.subprocess.CalledProcessError, SystemExit)):
                    refresh.main()
                self.assertFalse(refresh.AGENT.exists())
            finally:
                refresh.os.umask(old_mask)

    def test_install_is_not_confirmed_for_an_unexpected_version(self):
        record = dict(kind='iPhone')
        with tempfile.TemporaryDirectory() as tmp, patch.object(refresh.time, 'time', return_value=10), \
                patch.object(refresh, 'build', return_value=(Path(tmp), 500000)), \
                patch.object(refresh, 'check_installed', side_effect=[
                    dict(version='1', bundleVersion='3'), dict(version='1', bundleVersion='3'),
                    dict(version='1', bundleVersion='4')]), patch.object(refresh, 'device_info'):
            (Path(tmp) / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleVersion='3', CFBundleShortVersionString='1')))
            with self.assertRaises(RuntimeError):
                refresh.refresh('phone', record, Path(tmp), 10)
            self.assertNotIn('expires', record)

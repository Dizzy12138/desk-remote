"""Exercise the read-only installation checks without system receipts or services."""
import importlib.util
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('installed_mac', Path(__file__).with_name('installed-mac.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class Installation(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.app = self.base / 'Applications' / check.app.name
        self.library = self.base / 'Library'
        self.home = self.base / 'test-home'
        self.pkg = self.base / 'expanded'
        bundle = self.pkg / 'DeskRemoteApp.pkg/Payload' / check.app.name
        (self.pkg / 'DeskNetwork.pkg/Payload').mkdir(parents=True)
        (bundle / 'Contents/Resources').mkdir(parents=True)
        (bundle / 'Contents/Resources/desk-agent').write_bytes(b'agent')
        (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier='com.deskremote.app', CFBundleExecutable='DeskController',
            CFBundleShortVersionString='1.0.1')))
        shutil.copytree(bundle, self.app)
        self.receipt = '1.0.1'
        self.running = True

    def compare(self):
        def fake(exe, *args):
            if exe == '/usr/bin/codesign':
                return b''
            if exe == '/usr/sbin/pkgutil':
                return plistlib.dumps({'pkg-version': self.receipt})
            self.assertEqual((exe, *args), ('/bin/launchctl', 'print', 'system/local.deskremote.network'))
            return b' state = running\n' if self.running else b' state = waiting\n'

        with patch.object(check, 'command', fake):
            check.compare(self.pkg, self.app, library=self.library, home=self.home)

    def test_duplicate_and_unrelated_wrappers(self):
        wrapper = self.app.parent / 'Desk Remote-6.localized'
        shutil.copytree(self.app, wrapper / self.app.name)
        self.assertEqual(check.duplicates(self.app.parent), [wrapper.name])
        (wrapper / self.app.name / 'Contents/Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.example.other'}))
        self.assertEqual(check.duplicates(self.app.parent), [])

    def test_payload_and_location(self):
        self.compare()
        path = self.app / 'Contents/Resources/desk-agent'
        path.write_bytes(b'different')
        with self.assertRaisesRegex(SystemExit, '内容'):
            self.compare()
        path.unlink()
        path.symlink_to(self.base / 'other')
        with self.assertRaisesRegex(SystemExit, '内容'):
            self.compare()
        shutil.rmtree(self.app)
        with self.assertRaisesRegex(SystemExit, '缺失'):
            self.compare()

    def test_receipt_and_service(self):
        self.receipt = '1.0.0'
        with self.assertRaisesRegex(SystemExit, '收据'):
            self.compare()
        self.receipt = '1.0.1'
        self.running = False
        with self.assertRaisesRegex(SystemExit, '服务'):
            self.compare()

    def test_legacy_agent(self):
        folder = self.home / 'Library/LaunchAgents'
        folder.mkdir(parents=True)
        (folder / 'local.deskremote.agent.plist').touch()
        agent = self.home / 'Library/Application Support/DeskRemote/desk-agent'
        agent.parent.mkdir(parents=True)
        agent.write_bytes(b'old-agent')
        with self.assertRaisesRegex(SystemExit, '登录代理'):
            self.compare()
        agent.write_bytes(b'agent')
        self.compare()


if __name__ == '__main__':
    unittest.main()

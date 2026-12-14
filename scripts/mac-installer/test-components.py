"""Check native installer metadata on an inert payload, without invoking installer or launchd."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

resources = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory(prefix='desk-installer-fixture-', dir='/private/tmp') as temp:
    root = Path(temp)
    payload = root / 'payload'
    payload.mkdir()
    (payload / 'fixture').write_bytes(b'no executable')
    pages = root / 'pages'
    pages.mkdir()
    for name in ('welcome.html', 'conclusion.html'):
        (pages / name).write_bytes((resources / name).read_bytes())

    def run(*cmd):
        result = subprocess.run(cmd, capture_output=True, cwd=root,
                                env=dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=temp, TMPDIR=temp))
        assert result.returncode == 0, (cmd, result.stdout, result.stderr)

    for pkg, name, hooks in [('DeskNetwork', 'network-agent', 'network-package'),
                             ('DeskRemoteApp', 'app', 'host-package')]:
        run('/usr/bin/pkgbuild', '--root', payload, '--install-location', '/tmp/never-install',
            '--identifier', 'com.deskremote.' + name, '--version', '0.0.0',
            '--scripts', resources.parent / hooks, pkg + '.pkg')
    run('/usr/bin/productbuild', '--synthesize', '--package', 'DeskNetwork.pkg', '--package',
        'DeskRemoteApp.pkg', 'Distribution')
    original = (root / 'Distribution').read_bytes()
    for mode in ['release', 'test']:
        (root / 'Distribution').write_bytes(original)
        run(sys.executable, resources / 'distribution.py', 'Distribution', mode)
        run('/usr/bin/productbuild', '--distribution', 'Distribution', '--resources', pages,
            '--package-path', root, mode + '.pkg')
        run('/usr/sbin/pkgutil', '--expand-full', mode + '.pkg', mode)
        expanded = root / mode
        doc = ET.parse(expanded / 'Distribution')
        assert ('仅供内部测试' in doc.findtext('title')) == (mode == 'test')
        assert doc.find('options').get('hostArchitectures') == 'arm64'
        assert doc.find('domains').get('enable_anywhere') == 'false'
        assert doc.find('domains').get('enable_currentUserHome') == 'false'
        assert doc.find('domains').get('enable_localSystem') == 'true'
        assert doc.find('volume-check/allowed-os-versions/os-version').get('min') == '14.0'
        assert {a.get('id') for a in doc.findall('pkg-ref/must-close/app')} == {
            'com.deskremote.app', 'local.deskremote.controller'}
        for name in ('welcome', 'conclusion'):
            page = doc.find(name).get('file')
            assert (pages / page).read_bytes() == (expanded / 'Resources' / page).read_bytes()
        for name in ('preinstall', 'postinstall', 'maintenance.sh'):
            script = expanded / 'DeskNetwork.pkg/Scripts' / name
            assert os.access(script, os.X_OK) and script.read_bytes() == (resources.parent / 'network-package' / name).read_bytes()

print('Native Installer fixture metadata passed')

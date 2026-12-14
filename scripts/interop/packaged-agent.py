"""Run only the agent in a trusted, locally built Mac TEST package, with a synthetic HOME."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('package', type=Path)
parser.add_argument('--sha256', required=True)
args = parser.parse_args()
os.umask(0o077)
pkg = args.package.absolute()
if pkg.is_symlink() or not pkg.name.endswith(' Mac universal TEST.pkg') or not pkg.is_file():
    raise SystemExit('Expected local Mac TEST package')
with pkg.open('rb') as fp:
    digest = hashlib.sha256()
    for chunk in iter(lambda: fp.read(1 << 20), b''):
        digest.update(chunk)
if digest.hexdigest() != args.sha256:
    raise SystemExit('Did not match the supplied local test package digest')
with tempfile.TemporaryDirectory(prefix='desk-verified-mac-', dir='/private/tmp') as work:
    base = Path(work)
    unpacked = base / 'expanded'
    subprocess.run(['/usr/sbin/pkgutil', '--expand-full', pkg, unpacked], check=True)
    bundle = unpacked / 'DeskRemoteApp.pkg/Payload/Desk Remote.app'
    agent = bundle / 'Contents/Resources/desk-agent'
    for component in (bundle, agent):
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', component], check=True)
    if agent.resolve() != agent or not agent.is_file():
        raise SystemExit('Unexpected packaged agent path')
    home = base / 'home'
    home.mkdir()
    state = home / 'agent.json'
    environment = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home),
                       DESK_AGENT_STATE=str(state), PATH='/usr/bin:/bin')
    def check(mode, rc, message=b''):
        p = subprocess.run([agent, mode], cwd=home, stdin=subprocess.DEVNULL, env=environment,
                           timeout=8, capture_output=True)
        if p.returncode != rc or p.stdout.strip() != message:
            raise SystemExit(f'Unexpected installed agent result for {mode}, code {p.returncode}')
    check('registered-server', 0)
    if state.exists():
        raise SystemExit('Unexpected registration during discovery')
    addr = 'http://127.0.0.1:1'
    identity = dict(server=addr, name='fixture', id=str(uuid.uuid4()), deploymentRegistered=True, hostOnlyDeployment=True)
    original = json.dumps(identity).encode()
    state.write_bytes(original)
    check('registered-server', 78)
    check('run', 0)
    if state.read_bytes() != original:
        raise SystemExit('Incomplete registration was modified')
    identity['credential'] = 'fixture-only'
    state.write_text(json.dumps(identity))
    check('registered-server', 0, addr.encode())
    print('PASS packaged agent: empty setup, preserved legacy registration, no restart loop, valid registration')

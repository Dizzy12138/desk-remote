"""Run copies of the actual package hooks against an unprivileged fixture tree."""
from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile

scripts = Path(__file__).resolve().parents[1]
source = scripts / 'network-package'
render = runpy.run_path(str(Path(__file__).with_name('stage-scripts.py')))['render']
release = plistlib.loads((scripts / 'controller-info.plist').read_bytes())
with tempfile.TemporaryDirectory(prefix='dr-', dir='/private/tmp') as tmp:
    root = Path(tmp)
    library = root / 'Library'
    helpers = library / 'PrivilegedHelperTools'
    daemons = library / 'LaunchDaemons'
    base = library / 'Application Support/DeskRemoteNetwork'
    state = base / 'state'
    home = root / 'home'
    user = home / 'Library/Application Support/DeskRemote'
    login = home / 'Library/LaunchAgents/local.deskremote.agent.plist'
    app = root / 'Applications/Desk Remote.app'
    info = app / 'Contents/Info.plist'
    service = root / 'service'
    for d in (helpers, daemons, state, base / 'socket', user, login.parent, info.parent, service):
        d.mkdir(parents=True, exist_ok=True, mode=0o755)
    trace = root / 'trace'
    env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home), TRACE=str(trace), ROOT=tmp,
               SERVICE=str(service), STATE=str(state), TMPDIR=tmp, FIXTURE_UID='501')

    def tool(path, text):
        path.write_text('#!/bin/bash\nset -e\n' + text)
        path.chmod(0o755)
        return str(path)

    # No root execution, installation, ACL changes, launchd or system receipt access.
    mock = {
        '/bin/launchctl': tool(root / 'service-fixture', r"""
echo "service $1 $2" >> "$TRACE"
case "$1" in
    print) test -e "$SERVICE/${2##*/}" ;;
    bootout) if [[ "$BUSY" != 1 ]]; then /bin/rm -f "$SERVICE/${2##*/}"; fi ;;
    bootstrap)
        [[ "$3" == "$ROOT/Library/LaunchDaemons/"* ]] || exit 98
        file="${3##*/}"; touch "$SERVICE/${file%.plist}"
        if [[ "$file" == local.deskremote.operator.plist && "$OPERATOR_ERROR" != 1 && "$FIXTURE_UID" != 0 ]]; then
            "$ROOT/Library/PrivilegedHelperTools/local.deskremote.operator"
        fi ;;
    kickstart) [[ "$3" == gui/501/local.deskremote.agent ]] ;;
    *) exit 97 ;;
esac
"""),
        '/usr/bin/sudo': tool(root / 'user-fixture', r"""
[[ "$1" == -H && "$2" == -u && "$3" == fixture && "$HOME" == "$ROOT/home" ]] || exit 96
shift 3
exec "$@"
"""),
        '/usr/sbin/pkgutil': tool(root / 'receipt-fixture', 'echo "receipt $*" >> "$TRACE"\n'),
        '/usr/sbin/dseditgroup': tool(root / 'group-fixture', r"""
[[ "$*" == "-o checkmember -m fixture admin" ]] || exit 90
[[ "${FIXTURE_ADMIN:-1}" == 1 ]]
"""),
        '/usr/bin/install': '/usr/bin/true',
        '/bin/sleep': ':',
        '/bin/chmod': '/usr/bin/true',
        '/bin/rm': tool(root / 'remove-fixture', r"""
for path in "$@"; do
    case "$path" in
        -f|-rf|"$ROOT"/*) ;;
        Library/*) [[ "$PWD" == "$ROOT/home" ]] || exit 95 ;;
        *) exit 94 ;;
    esac
done
exec /bin/rm "$@"
"""),
    }

    def sandbox(name, destination):
        script = render((source / name).read_text(), release['CFBundleShortVersionString'], release['CFBundleVersion'])
        script = script.replace('/Library/', tmp + '/Library/').replace('in /Library ', 'in ' + tmp + '/Library ')
        script = script.replace('/Applications/', tmp + '/Applications/')
        # No live socket even on loopback. The fake CLI checks its endpoint.
        script = script.replace('-S "$', '-f "$')
        script = script.replace('"$EUID" == 0', '1 == 1')
        script = script.replace('$(/usr/bin/stat -f %u /dev/console)', '$FIXTURE_UID')
        script = script.replace('$(/usr/bin/id -un "$uid")', 'fixture')
        script = script.replace('$(/usr/bin/id -u "$user")', '$FIXTURE_UID')
        for actual, fixture in mock.items():
            script = script.replace(actual, fixture)
        assert all(cmd not in script for cmd in mock)
        assert '/dev/console' not in script and '$EUID' not in script
        destination.write_text(script)
        destination.chmod(0o755)
        return destination

    pre = sandbox('preinstall', root / 'preinstall')
    post = sandbox('postinstall', root / 'postinstall')
    sandbox('maintenance.sh', root / 'maintenance.sh')
    main = sandbox('maintenance.sh', helpers / 'local.deskremote.maintenance')
    sandbox('operator.sh', helpers / 'local.deskremote.operator')
    cli = helpers / 'local.deskremote.tailscale'
    tool(cli, r"""
[[ "$1" == "--socket=$ROOT/Library/Application Support/DeskRemoteNetwork/socket/tailscaled.sock" ]] || exit 93
if [[ "$2" == set ]]; then [[ "$3" == --operator=fixture && "$SET_ERROR" != 1 ]] || exit 92; echo "operator $FIXTURE_UID" >> "$TRACE"; exit 0; fi
[[ "$2 $3 $4" == "version --daemon --json" ]] || exit 91
echo "{\"long\":\"x-deskremote-direct-only\",\"daemonLong\":\"${DAEMON_LONG:-x-deskremote-direct-only}\"}"
""")
    Path(str(cli) + 'd').write_text('inert fixture')
    for p in source.glob('*.plist'):
        (daemons / p.name).write_bytes(p.read_bytes())
    info.write_bytes((scripts / 'controller-info.plist').read_bytes())
    current = plistlib.loads(info.read_bytes())
    for p in (user / 'desk-agent', login):
        p.write_text('login component')
    secrets = [user / 'agent.json', user / 'controller.json', state / 'tailscaled.state', home / 'download']
    for p in secrets:
        p.write_bytes(b'unmodified')
    (base / 'socket/tailscaled.sock').touch()

    def run(command, *args, success=True, **options):
        trace.write_text('')
        r = subprocess.run([command, *args], cwd=root, env=dict(env, **options), capture_output=True, timeout=15)
        assert (r.returncode == 0) == success, (args, r.returncode, r.stderr)
        assert all(p.read_bytes() == b'unmodified' for p in secrets)
        return trace.read_text()

    assert not run(pre)
    assert not run(pre, 'pkg', 'dest', '/Volumes/other', success=False)
    info.write_bytes(plistlib.dumps(dict(current, CFBundleVersion='9999')))
    assert not run(pre, success=False) and not run(main, 'uninstall', success=False)
    info.write_bytes(plistlib.dumps(current))
    assert not run(main, 'invalid', success=False)
    assert not run(main, 'uninstall', 'extra', success=False)
    for path in (state, cli, app, base / 'socket', helpers):
        real = path.with_name(path.name + '.saved')
        path.rename(real)
        path.symlink_to(real)
        assert not run(pre, success=False)
        path.unlink()
        real.rename(path)
    (state / 'network.log').symlink_to(secrets[0])
    assert not run(main, 'repair', success=False)
    (state / 'network.log').unlink()
    login_job = service / 'local.deskremote.agent'
    access = state / 'access.uids'
    # An unattended installation at loginwindow defers approval to the first login.
    assert 'service bootstrap' in run(post, FIXTURE_UID='0') and not (state / 'operator.uid').exists()
    assert not access.exists()
    # The boot job approves the first account that signs in after it.
    boot = helpers / 'local.deskremote.operator'
    assert 'operator 501' in run(boot)
    assert access.read_text() == '501\n' and (state / 'operator.uid').read_text() == '501\n'
    for name in ('access.uids', 'operator.uid', 'operator.ready'):
        (state / name).unlink()
    # Access problems never fail the installation itself.
    assert 'operator 5' not in run(post, SET_ERROR='1', FIXTURE_ADMIN='0', OPERATOR_ERROR='1')
    assert not (state / 'operator.ready').exists()
    access.unlink()
    trace_text = run(main, 'repair')
    assert 'kickstart' not in trace_text and 'operator 501' in trace_text
    assert (state / 'operator.uid').read_text() == '501\n' and access.read_text() == '501\n'
    # Any administrator may repair for a second account. An administrator
    # already has write access, so the first account keeps the operator slot.
    assert 'operator 5' not in run(main, 'repair', FIXTURE_UID='502')
    assert access.read_text() == '501\n502\n' and (state / 'operator.uid').read_text() == '501\n'
    assert 'operator 503' in run(main, 'repair', FIXTURE_UID='503', FIXTURE_ADMIN='0')
    assert access.read_text() == '501\n502\n503\n' and (state / 'operator.uid').read_text() == '503\n'
    # Re-approval is idempotent.
    run(main, 'repair', FIXTURE_UID='502')
    assert access.read_text() == '501\n502\n503\n'
    assert 'service bootstrap' in run(main, 'repair', SET_ERROR='1', FIXTURE_UID='504', FIXTURE_ADMIN='0',
                                      success=False)
    assert 'service bootstrap' in run(main, 'repair', DAEMON_LONG='legacy', success=False)
    # The boot job re-applies access and leaves existing approvals alone.
    (state / 'operator.ready').write_text('501\n')
    run(boot)
    assert access.read_text() == '501\n502\n503\n504\n'
    # ...and never approves another account by itself once any account is approved.
    (state / 'operator.ready').unlink()
    assert 'operator 5' not in run(boot, FIXTURE_UID='505', FIXTURE_ADMIN='0')
    assert access.read_text() == '501\n502\n503\n504\n'
    # Upgrades from 1.0.1 seed the approved list from the single operator.
    saved = access.read_text()
    access.unlink()
    run(main, 'repair', FIXTURE_UID='503', FIXTURE_ADMIN='0')
    assert access.read_text() == '503\n'
    access.write_text(saved)
    login_job.touch()
    assert 'service kickstart' in run(main, 'repair')
    assert 'receipt' not in run(main, 'uninstall', BUSY='1', success=False) and app.exists()
    assert 'receipt --forget com.deskremote.app' in run(main, 'uninstall')
    assert all(not p.exists() for p in (app, main, cli, login, user / 'desk-agent', login_job))
    assert not list(daemons.iterdir()) and not list(helpers.iterdir()) and not list(service.iterdir())
    assert (state / 'operator.uid').read_text() == '503\n'

print('Maintenance and removal fixtures passed')

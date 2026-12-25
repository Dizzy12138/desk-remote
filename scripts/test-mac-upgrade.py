"""Exercise the Installer migration on fixtures, without launchctl or real user data."""
from pathlib import Path
import plistlib
import runpy
import subprocess
import sys
import tempfile

scripts = Path(__file__).resolve().parent
current = plistlib.loads((scripts / 'controller-info.plist').read_bytes())
render = runpy.run_path(str(scripts / 'mac-installer' / 'stage-scripts.py'))['render']


def app(path, version, identifier='com.deskremote.app', build=None):
    contents = path / 'Contents'
    contents.mkdir(parents=True, exist_ok=True)
    info = dict(current, CFBundleIdentifier=identifier, CFBundleShortVersionString=version)
    if build is not None:
        info['CFBundleVersion'] = build
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))


with tempfile.TemporaryDirectory(prefix='desk-migration-', dir='/private/tmp') as temp:
    root = Path(temp)
    apps = root / 'Applications'
    support = root / 'Library/Application Support'
    support.mkdir(parents=True)
    trace = root / 'trace'
    env = dict(HOME=temp, PATH='/usr/bin:/bin:/usr/sbin:/sbin', TMPDIR=temp, TRACE=str(trace))

    def executable(name, source):
        out = root / name
        out.write_text('#!/bin/bash\nset -e\n' + source)
        out.chmod(0o700)
        return out

    # Replace native service and login-user commands in all fixture copies, even when the scenario
    # should exit early. An unexpected call must never touch a real launchd job or real user state.
    launch = executable('service-fixture', r"""
echo "service $1" >> "$TRACE"
if [[ "$1" == asuser ]]; then
    echo "postinstall $*" >> "$TRACE"
elif [[ "$1" == print-disabled ]]; then
    [[ "$DISABLED" != unknown ]] || exit 63
    if [[ "$DISABLED" == 1 ]]; then echo '"local.deskremote.agent" => disabled'; fi
    if [[ "$DISABLED" == 2 ]]; then echo '"local.deskremote.agent"   =>    true'; fi
elif [[ "$1" == print ]]; then
    if [[ -e "$TRACE.draining" ]]; then
        rm "$TRACE.draining"
        exit 0
    fi
    [[ -f "$TRACE.loaded" ]]
elif [[ "$1" == bootout ]]; then
    [[ "$FAIL_BOOTOUT" != 1 ]] || exit 64
    if [[ "$DELAY_BOOTOUT" == 1 ]]; then touch "$TRACE.draining"; fi
    rm -f "$TRACE.loaded"
    if [[ "$CANCEL_STOP" == 1 ]]; then kill -TERM "$PPID"; fi
    exit 0
elif [[ "$1" == bootstrap ]]; then
    [[ ! -e "$TRACE.draining" ]] || exit 5
    if [[ ! -e "$TRACE.attempt" ]]; then
        touch "$TRACE.attempt"
        if [[ "$FAIL_BOOTSTRAP" == 1 ]]; then exit 65; fi
        if [[ "$CANCEL" == 1 ]]; then
            touch "$TRACE.loaded"
            kill -TERM "$PPID"
            exit 0
        fi
    fi
    touch "$TRACE.loaded"
fi
""")
    as_user = executable('user-fixture', r"""
[[ "$1" == -H && "$2" == -u && "$3" == fixture ]] || exit 95
[[ "$USER_CHECK_FAILURE" != 1 ]] || exit 97
shift 3
exec "$@"
""")

    for phase in ['preinstall', 'postinstall']:
        raw = (scripts / 'host-package' / phase).read_text()
        # Hooks refuse to run until package-mac.sh writes the release in.
        unstaged = root / ('unstaged-' + phase)
        unstaged.write_text(raw)
        assert subprocess.run(['/bin/bash', str(unstaged)], env=env, capture_output=True).returncode != 0
        raw = render(raw, current['CFBundleShortVersionString'], current['CFBundleVersion'])
        raw = raw.replace('/Applications/', str(apps) + '/').replace('/Library/Application Support/', str(support) + '/')
        raw = raw.replace('$HOME' + str(support), '$HOME/Library/Application Support')
        raw = raw.replace('/Library/Managed Preferences/', str(root / 'Managed Preferences') + '/')
        raw = raw.replace('$(/usr/bin/stat -f %Su /dev/console)', '$FIXTURE_USER')
        raw = raw.replace('$(/usr/bin/id -u "$login_user")', '501')
        raw = raw.replace('/usr/bin/sudo', str(as_user)).replace('/bin/launchctl', str(launch))
        raw = raw.replace('/usr/sbin/chown', '/usr/bin/false')
        assert '/dev/console' not in raw and str(apps) in raw and '/bin/launchctl' not in raw
        assert '/usr/bin/sudo' not in raw and '/usr/sbin/chown' not in raw
        (root / phase).write_text(raw)

    def install(phase, success=True):
        result = subprocess.run(['/bin/bash', str(root / phase)], env=dict(env, FIXTURE_USER='loginwindow'),
                                capture_output=True)
        assert (result.returncode == 0) == success, result.stderr

    target = apps / 'Desk Remote.app'
    app(target, '0.5.4', 'local.deskremote.controller')
    for i in range(6):
        wrapper = apps / ('Desk Remote' + (f'-{i}' if i else '') + '.localized')
        app(wrapper / target.name, '0.7.0' if i < 2 else '1.0.0')
    unrelated = apps / 'Desk Remote-6.localized' / target.name
    app(unrelated, '1.0.0', 'com.example.other')
    future = apps / 'Desk Remote-7.localized' / target.name
    app(future, '2.0.0')
    failed = apps / 'Desk Remote-8.localized' / target.name
    app(failed, current['CFBundleShortVersionString'], build=current['CFBundleVersion'])
    (failed.parent / '.localized').mkdir()
    newer = apps / 'Desk Remote-9.localized' / target.name
    app(newer, current['CFBundleShortVersionString'], build=str(int(current['CFBundleVersion']) + 1))
    legacy_info = (target / 'Contents/Info.plist').read_bytes()
    install('preinstall')
    assert (target / 'Contents/Info.plist').read_bytes() == legacy_info
    assert next(support.glob('DeskRemote-Legacy.*/*.previous/Contents/Info.plist')).read_bytes() == legacy_info
    install('postinstall', False)
    assert failed.exists() and newer.exists()
    app(target, current['CFBundleShortVersionString'])
    install('postinstall', False)
    for name in ('MacOS/DeskController', 'Resources/desk-agent', 'Resources/install-agent.sh',
                 'Resources/Vendor/Sunshine.app/Contents/MacOS/Sunshine',
                 'Resources/Vendor/Moonlight.app/Contents/MacOS/Moonlight'):
        binary = target / 'Contents' / name
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_text('fixture')
        binary.chmod(0o755)
    binary.chmod(0o644)
    install('postinstall', False)
    binary.unlink()
    binary.symlink_to(launch)
    install('postinstall', False)
    binary.unlink()
    binary.write_text('fixture')
    binary.chmod(0o755)
    install('postinstall')
    assert len(list(support.glob('*/*.previous'))) == 8
    assert not failed.parent.exists() and newer.is_dir()
    assert unrelated.is_dir() and future.is_dir()
    install('preinstall')
    install('postinstall')
    assert len(list(support.glob('*/*.previous'))) == 8 and target.is_dir()
    app(target, '1.0.0', 'com.example.unrelated')
    install('preinstall', False)
    app(target, '2.0.0', build='2000')
    install('preinstall', False)
    assert target.is_dir()

    app(target, current['CFBundleShortVersionString'])
    agent = executable('test-agent', r"""
[[ -z "$DESK_AGENT_USE_KEYCHAIN" && -z "$DESK_AGENT_STATE" ]] || exit 96
echo "agent $*" >> "$TRACE"
if [[ "$1" == once && -n "$ONCE_STATUS" ]]; then exit "$ONCE_STATUS"; fi
if [[ "$1" == setup-url ]]; then [[ "$DESK_SETUP_LINK" == fixture-link ]] || exit 94; fi
""")
    env.update(DESK_AGENT_BINARY=str(agent), DESK_AGENT_USE_KEYCHAIN='1')
    guarded = root / 'install-agent.sh'
    guarded.write_text((scripts / 'install-agent.sh').read_text().replace('/bin/launchctl', str(launch)))
    assert '/bin/launchctl' not in guarded.read_text()
    identity = support / 'DeskRemote/agent.json'
    dest = identity.parent / 'desk-agent'
    plist = root / 'Library/LaunchAgents/local.deskremote.agent.plist'
    upgrade = '--upgrade-existing'

    def run(*args, status=0, script=guarded, **options):
        trace.write_text('')
        trace.with_suffix('.attempt').unlink(missing_ok=True)
        loaded = trace.with_suffix('.loaded')
        loaded.unlink(missing_ok=True)
        if options.get('NO_JOB') != '1':
            loaded.touch()
        result = subprocess.run(['/bin/bash', script, *args], env=dict(env, **options), capture_output=True)
        assert result.returncode == status, (args, result.returncode, result.stderr)
        return trace.read_text().splitlines()

    assert run(upgrade) == [] and not identity.exists()
    identity.parent.mkdir()
    identity.write_text('fixture')
    assert run(upgrade) == [] and not dest.exists()  # No login item yet.
    dest.write_bytes(agent.read_bytes())
    dest.chmod(0o700)
    plist.parent.mkdir()
    clean = {'Label': 'local.deskremote.agent', 'ProgramArguments': [str(dest), 'run']}
    stale = dict(clean, EnvironmentVariables={'DESK_AGENT_USE_KEYCHAIN': '1'})
    plist.write_bytes(plistlib.dumps(clean))
    assert run(upgrade) == ['service print-disabled', 'service print'] and plistlib.loads(plist.read_bytes()) == clean

    # Existing identity survives failed heartbeats, malformed state, expired credentials and network errors.
    for code in [1, 78]:
        assert run(status=code, ONCE_STATUS=str(code)) == ['agent once']
        assert identity.read_text() == 'fixture'
    assert run(status=78, DESK_AGENT_STATE=str(root / 'other.json')) == []
    assert run('--url', 'fixture-link')[0] == 'agent setup-url -'
    assert run('--rebind-url', DESK_SETUP_LINK='fixture-link')[0] == 'agent setup-url --rebind -'

    # An inherited opt-in in the old plist is removed even if the running agent binary is unchanged.
    plist.write_bytes(plistlib.dumps(stale))
    actions = run(upgrade)
    assert 'service bootout' in actions and 'service bootstrap' in actions
    assert not any(x.startswith('agent ') or x == 'service enable' for x in actions)
    installed = plistlib.loads(plist.read_bytes())
    assert 'EnvironmentVariables' not in installed and installed['ProgramArguments'] == [str(dest), 'run']
    assert installed['KeepAlive']['SuccessfulExit'] is False
    assert run(upgrade) == ['service print-disabled', 'service print']
    dest.write_text('old executable')
    actions = run(upgrade, DELAY_BOOTOUT='1')
    assert actions[actions.index('service bootout') + 1:actions.index('service bootstrap')].count('service print') >= 2
    assert dest.read_bytes() == agent.read_bytes() and 'service bootstrap' in actions
    assert identity.read_text() == 'fixture' and identity.stat().st_mode & 0o777 == 0o600
    plist.write_bytes(plistlib.dumps(stale))
    assert run(upgrade, DISABLED='1') == ['service print-disabled']
    assert 'EnvironmentVariables' not in plistlib.loads(plist.read_bytes())

    # An enabled but unloaded job can be restored without rewriting custom settings.
    custom = dict(clean, RunAtLoad=False, ThrottleInterval=120)
    plist.write_bytes(plistlib.dumps(custom))
    same = plist.read_bytes()
    actions = run(upgrade, NO_JOB='1')
    assert 'service bootstrap' in actions and 'service kickstart' not in actions
    assert 'service bootout' not in actions and plist.read_bytes() == same
    assert run(upgrade, NO_JOB='1', DISABLED='2') == ['service print-disabled']
    assert run(upgrade, NO_JOB='1', DISABLED='unknown', status=1) == ['service print-disabled']
    plist.write_bytes(plistlib.dumps(dict(custom, Disabled=True)))
    assert run(upgrade, NO_JOB='1') == ['service print-disabled']
    assert plistlib.loads(plist.read_bytes())['Disabled']

    # A failed bootout, failed bootstrap or cancellation after bootstrap restores
    # both files byte-for-byte, and only restores a job that was initially loaded.
    original = plistlib.dumps(dict(stale, EnvironmentVariables={'DESK_AGENT_USE_KEYCHAIN': '1', 'LANG': 'C'}))
    old = b'old executable'
    for options, status, launches in [
        ({'FAIL_BOOTOUT': '1'}, 64, 0), ({'FAIL_BOOTSTRAP': '1'}, 1, 2),
        ({'CANCEL_STOP': '1', 'DELAY_BOOTOUT': '1'}, 143, 1),
        ({'CANCEL': '1'}, 143, 2), ({'FAIL_BOOTSTRAP': '1', 'NO_JOB': '1'}, 1, 1)
    ]:
        plist.write_bytes(original)
        dest.write_bytes(old)
        actions = run(upgrade, status=status, **options)
        assert actions.count('service bootstrap') == launches, actions
        assert trace.with_suffix('.loaded').exists() == ('NO_JOB' not in options)
        assert plist.read_bytes() == original and dest.read_bytes() == old
        assert not list(dest.parent.glob('.desk-upgrade.*')) and identity.read_text() == 'fixture'
        assert not any(x.startswith('agent ') or x == 'service enable' for x in actions)
    assert 'service bootstrap' in run(upgrade)
    assert dest.read_bytes() == agent.read_bytes()
    assert plistlib.loads(plist.read_bytes())['EnvironmentVariables'] == {'LANG': 'C'}
    dest.unlink()
    run(upgrade, NO_JOB='1', FAIL_BOOTSTRAP='1', status=1)
    assert not dest.exists()
    assert 'service bootstrap' in run(upgrade, NO_JOB='1')

    # Make the managed enrollment branch observable. Test the actual postinstall decision under a
    # synthetic signed-in user, with all privileged calls replaced above.
    (support / 'DeskRemote/enrollment.json').write_text('managed fixture')
    post = root / 'postinstall'
    identity.write_bytes(b'')
    assert run(status=78, ONCE_STATUS='78') == ['agent once']
    assert run(upgrade) == []
    assert run(script=post, FIXTURE_USER='fixture')[-1].endswith(upgrade)
    assert run(script=post, FIXTURE_USER='fixture', USER_CHECK_FAILURE='1', status=78) == []
    assert identity.read_bytes() == b''
    identity.unlink()
    identity.symlink_to(root / 'missing')
    assert run(script=post, FIXTURE_USER='fixture')[-1].endswith(upgrade)
    assert run(status=78) == [] and run(upgrade, status=78) == [] and identity.is_symlink()
    identity.unlink()
    assert run(script=post, FIXTURE_USER='fixture')[-1].endswith('--managed')
    assert run()[:2] == ['agent enroll', 'agent once']
    identity.write_text('fixture')
    other = root / 'unrelated'
    other.write_text('unrelated')
    for link in [identity, dest, plist, identity.parent / 'controller.json', identity.parent / 'agent.log']:
        original = link.with_name(link.name + '.saved')
        if link.exists():
            link.rename(original)
        link.symlink_to(other)
        assert run(upgrade, status=78) == [] and other.read_text() == 'unrelated'
        link.unlink()
        if original.exists():
            original.rename(link)
    assert identity.read_text() == 'fixture'

print('macOS upgrade fixtures passed')
for case in ('test-components.py', 'test-maintenance.py'):
    subprocess.run([sys.executable, '-I', scripts / 'mac-installer' / case], check=True)

"""Read-only check of a Mac installation against a trusted Desk Remote package.

Never starts the client or reads registration, pairing or account information.
Run as the user who performed the upgrade, after the system Installer exits.
"""
import argparse
import os
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import tempfile

verify = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'verify-distribution.py'))
digest = verify['digest']
app = Path('/Applications/Desk Remote.app')


def command(*args):
    return subprocess.run(args, check=True, capture_output=True, timeout=90).stdout


def checked(path):
    if path.resolve() != path or not path.exists():
        raise SystemExit('目标缺失或路径被重定向 ' + str(path))
    return path


def duplicates(directory):
    copies = []
    for wrapper in directory.glob('Desk Remote*.localized'):
        if not re.fullmatch(r'Desk Remote(?:-[0-9]+)?\.localized', wrapper.name):
            continue
        info = wrapper / app.name / 'Contents/Info.plist'
        if info.resolve() != info or not info.is_file():
            continue
        try:
            metadata = plistlib.loads(info.read_bytes())
        except (OSError, plistlib.InvalidFileException, ValueError):
            continue
        if (metadata.get('CFBundleIdentifier') == 'com.deskremote.app'
                and metadata.get('CFBundleExecutable') == 'DeskController'):
            copies.append(wrapper.name)
    return sorted(copies)


def compare(expanded, installed, *, library=Path('/Library'), home=None):
    packages = [expanded / (name + '.pkg') for name in ('DeskRemoteApp', 'DeskNetwork')]
    expected = packages[0] / 'Payload' / app.name
    version = plistlib.loads((expected / 'Contents/Info.plist').read_bytes())['CFBundleShortVersionString']
    entries = verify['tree'](expected)
    if verify['tree'](checked(installed)) != entries:
        raise SystemExit('已安装应用内容与指定安装包不一致')
    command('/usr/bin/codesign', '--verify', '--deep', '--strict', installed)
    files = verify['tree'](packages[1] / 'Payload')
    for name, entry in files.items():
        path = checked(library / name)
        mode = path.stat().st_mode
        if (not path.is_file() or path.stat().st_uid != 0 or mode & 0o022
                or entry != ('file', mode & 0o111, digest(path))):
            raise SystemExit('专属服务文件权限或内容不匹配 ' + str(name))
    for receipt in ('com.deskremote.app', 'com.deskremote.network-agent'):
        data = plistlib.loads(command('/usr/sbin/pkgutil', '--pkg-info-plist', receipt))
        if data.get('pkg-version') != version:
            raise SystemExit('安装收据版本不匹配 ' + receipt)
    status = command('/bin/launchctl', 'print', 'system/local.deskremote.network')
    if not re.search(rb'(?m)^\s*state = running\s*$', status):
        raise SystemExit('组网服务未运行')
    user_library = (home or Path.home()) / 'Library'
    login = user_library / 'LaunchAgents/local.deskremote.agent.plist'
    if login.exists() or login.is_symlink():
        agent = checked(user_library / 'Application Support/DeskRemote/desk-agent')
        if not agent.is_file() or digest(agent) != digest(expected / 'Contents/Resources/desk-agent'):
            raise SystemExit('当前用户的登录代理仍为其他版本')
    print(f'PASS {version} · 应用 {len(entries)} 项 · 组网文件 {len(files)} 项 · 收据与服务状态正常')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package', type=Path)
    parser.add_argument('--sha256', required=True)
    args = parser.parse_args()
    if not re.fullmatch('[0-9a-f]{64}', args.sha256) or digest(args.package) != args.sha256:
        raise SystemExit('安装包摘要不匹配')
    copies = duplicates(app.parent)
    if copies:
        raise SystemExit(f'发现 {len(copies)} 个额外的 Desk Remote 应用副本，标准入口存在={app.is_dir()}')
    os.umask(0o077)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            unpacked = Path(tmp) / 'expanded'
            command('/usr/sbin/pkgutil', '--expand-full', args.package.absolute(), unpacked)
            compare(unpacked, app)
    except subprocess.CalledProcessError as error:
        raise SystemExit(f'安装检查失败 {error.cmd[0]} 返回 {error.returncode}') from None


if __name__ == '__main__':
    main()

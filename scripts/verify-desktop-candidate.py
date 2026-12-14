"""Re-open the two ticket-free internal installers. Never install or contact a coordinator."""
from pathlib import Path
import argparse
import json
import os
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
VERIFY = runpy.run_path(str(HERE / 'verify-distribution.py'))
NOTICES = runpy.run_path(str(HERE / 'package-notices.py'))
STAGE = runpy.run_path(str(HERE / 'mac-installer' / 'stage-scripts.py'))['stage']
digest = VERIFY['digest']
network = ('tailscale.exe', 'tailscaled.exe', 'wintun.dll', 'LICENSE', 'WINTUN-LICENSE.txt')


def require(cond, message):
    if not cond:
        raise SystemExit(message)


def version():
    mac = plistlib.loads((HERE / 'controller-info.plist').read_bytes())['CFBundleShortVersionString']
    win = ET.parse(ROOT / 'Sources/DeskWindows/DeskWindows.csproj').findtext('PropertyGroup/Version')
    swift = re.search(r'public static let version = "([^"]+)"', (ROOT / 'Sources/DeskCore/DeskAPI.swift').read_text())
    require(mac == win and swift and swift.group(1) == mac, '客户端版本不一致')
    return mac


def verify_network(folder, platform):
    subprocess.run([sys.executable, '-I', HERE / 'verify-direct-network.py', folder, platform], check=True)


def check_exe(path, work):
    # Without --assets, verify-distribution expects the MSI helper (zero embedded assets).
    # Reconstruct the complete expected TEST payload independently of the publish directory.
    artifacts = work / 'expected-exe'
    artifacts.mkdir()
    src = ROOT / 'local/direct-win'
    verify_network(src, 'windows')
    for name in network:
        shutil.copyfile(src / name, artifacts / name)
    for name in ('Sunshine.zip', 'Moonlight.zip'):
        shutil.copyfile(ROOT / 'local/windows-vendor' / name, artifacts / name)
    VERIFY['verify_win_assets'](artifacts)
    (artifacts / 'network-hashes.json').write_bytes(json.dumps({n: digest(src / n) for n in network}).encode())
    (artifacts / 'THIRD-PARTY.txt').write_bytes(NOTICES['notices'](False).encode())
    custom = os.environ.get('DESK_TEST_SUNSHINE_EXE')
    expected = os.environ.get('DESK_TEST_SUNSHINE_SHA256')
    if custom or expected:
        require(custom and expected, '测试采集组件和 SHA-256 必须同时指定')
        stage = runpy.run_path(str(HERE / 'sunshine/stage-test.py'))['stage']
        stage(artifacts, Path(custom), expected)
    VERIFY['verify_windows'](path, artifacts, False)
    print('PASS Windows x64 single file, verified embedded payloads and notices, no deployment ticket or pilot CA')


def check_pkg(path, work, expected_version):
    expanded = work / 'expanded'
    subprocess.run(['/usr/sbin/pkgutil', '--expand-full', path, expanded], check=True)
    doc = ET.parse(expanded / 'Distribution')
    VERIFY['verify_mac_destination'](expanded / 'DeskRemoteApp.pkg/PackageInfo')
    require('仅供内部测试' in doc.findtext('title', ''), '预期为内部测试版本')
    require(doc.find('options').get('hostArchitectures') == 'arm64,x86_64', '架构错误')
    build = plistlib.loads((HERE / 'controller-info.plist').read_bytes())['CFBundleVersion']
    hooks = work / 'hooks'
    for name, folder in [('DeskRemoteApp', 'host-package'), ('DeskNetwork', 'network-package')]:
        part = expanded / (name + '.pkg')
        require(ET.parse(part / 'PackageInfo').getroot().get('version') == expected_version, '子包版本错误')
        STAGE(HERE / folder, hooks / folder, expected_version, build)
        require(VERIFY['tree'](part / 'Scripts') == VERIFY['tree'](hooks / folder), '安装脚本与工作区不一致')
    for page in ('welcome.html', 'conclusion.html'):
        require(digest(expanded / 'Resources' / page) == digest(HERE / 'mac-installer' / page), '引导页面不一致')
    app = expanded / 'DeskRemoteApp.pkg/Payload/Desk Remote.app'
    resources = app / 'Contents/Resources'
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    require(info['CFBundleShortVersionString'] == expected_version and
            info['CFBundleIdentifier'] == 'com.deskremote.app', '应用版本或标识不一致')
    require(not any((resources / f).exists() for f in ('enrollment.json', 'controller-enrollment.json')),
            '通用包内不能有登记文件')
    require(digest(resources / 'install-agent.sh') == digest(HERE / 'install-agent.sh'),
            '包内的用户代理升级脚本与工作区不一致')
    VERIFY['verify_mac_apps'](resources / 'Vendor')
    require((resources / 'Vendor/THIRD-PARTY.txt').read_bytes() == NOTICES['notices'](False).encode(), '声明不一致')
    for component in (app, resources / 'desk-agent'):
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', component], check=True)
    # The GUI may request owner-initiated recovery. The unattended helper must
    # never be linked to a credential lookup or interpret the old opt-in flag.
    agent = (resources / 'desk-agent').read_bytes()
    for symbol in (b'_SecItemCopyMatching', b'_SecItemUpdate', b'_SecItemAdd', b'_SecItemDelete',
                   b'DESK_AGENT_USE_KEYCHAIN', b'com.deskremote.agent'):
        require(symbol not in agent, '后台代理仍引用旧钥匙串逻辑')
    require(b'com.deskremote.agent' in (app / 'Contents/MacOS/DeskController').read_bytes(),
            '缺少前台旧身份恢复界面')
    tools = expanded / 'DeskNetwork.pkg/Payload/PrivilegedHelperTools'
    direct = Path(os.environ.get('DESK_MAC_NETWORK_DIR') or ROOT / 'local/direct-mac')
    for binary in (app / 'Contents/MacOS/DeskController', resources / 'desk-agent',
                   resources / 'Vendor/Moonlight.app/Contents/MacOS/Moonlight',
                   tools / 'local.deskremote.tailscale', tools / 'local.deskremote.tailscaled'):
        subprocess.run(['/usr/bin/lipo', binary, '-verify_arch', 'arm64', 'x86_64'], check=True)
    verify_network(direct, 'macos')
    for name in ('tailscale', 'tailscaled', 'maintenance', 'operator'):
        expected = direct / name if name.startswith('tailscale') else hooks / 'network-package' / (name + '.sh')
        require(digest(tools / ('local.deskremote.' + name)) == digest(expected), name + ' 与本期构建不符')
    print('PASS Mac universal, Installer pages and scripts, app integrity, maintenance and direct-only binaries')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--only', choices=('windows', 'macos'))
    args = parser.parse_args()
    revision = version()
    paths = {'windows': args.directory / f'Desk Remote {revision} Windows x64 TEST.exe',
             'macos': args.directory / f'Desk Remote {revision} Mac universal TEST.pkg'}
    os.umask(0o077)
    results = {}
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for platform, path in paths.items():
            if args.only and args.only != platform:
                continue
            require(path.is_file() and not path.is_symlink(), f'缺少 {path.name}')
            original = digest(path)
            if platform == 'windows':
                check_exe(path, work)
            else:
                check_pkg(path, work, revision)
            require(original == digest(path), '检查期间安装包发生变化')
            results[path.name] = original
    if args.only:
        return
    content = ''.join(f'{value}  {name}\n' for name, value in sorted(results.items()))
    manifest = args.directory / 'SHA256SUMS'
    if manifest.exists():
        require(manifest.read_text() == content, '旧校验清单与包不匹配，请使用新目录。')
    else:
        with manifest.open('x') as output:
            output.write(content)
    print(content, end='')


if __name__ == '__main__':
    main()

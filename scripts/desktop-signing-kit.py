"""Private rebuild inputs for the two desktop platforms. Never sign, install, upload or include a user profile."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import tempfile
import zipfile

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
checks = runpy.run_path(str(SCRIPTS / 'verify-desktop-candidate.py'))
digest = checks['digest']
require = checks['require']
upstream = checks['VERIFY']['WIN_ASSETS']
mac_assets = {
    'Sunshine.dmg': '795f03a389c5726f9a7b15f501dc1ddf204b442cae565859ac83aae027a9e07c',
    'Moonlight.dmg': '43617e5210d53968fcfb4a46526d1625a9056c6fe97e731673c31193dae776fc',
}
sources = [
    'Package.swift', 'THIRD_PARTY_NOTICES.md', 'docs/desktop-release-1.0.1.md',
    'docs/distribution-checks.md', 'docs/direct-only-1.0.1.md',
    'docs/desktop-rollout.md', 'server/scripts/check-desktop.mjs',
    'assets/DeskRemote.ico', 'assets/DeskRemote.icns', 'assets/desk-remote-mark.png',
    'installer/windows/DeskRemote.wixproj', 'installer/windows/DeskRemote.wxs',
    'scripts/THIRD-PARTY.txt', 'scripts/controller-info.plist',
    'scripts/build-desktop-network.sh', 'scripts/build-mac.sh', 'scripts/build-windows.sh',
    'scripts/package-mac.sh', 'scripts/install-agent.sh', 'scripts/package-notices.py',
    'scripts/source-archives.py', 'scripts/desktop-origin.py', 'scripts/verify-distribution.py',
    'scripts/verify-direct-network.py', 'scripts/verify-desktop-candidate.py', 'scripts/desktop-signing-kit.py',
    'scripts/test-msi.py', 'scripts/test-desktop-origin.py', 'scripts/test-mac-upgrade.py',
    'scripts/test-package-notices.py', 'scripts/test-source-archives.py', 'scripts/test-distribution.py',
    'scripts/licenses/GPL-3.0.txt', 'scripts/licenses/Tailscale.txt',
    'scripts/host-package/preinstall', 'scripts/host-package/postinstall',
    'scripts/network-package/preinstall', 'scripts/network-package/postinstall',
    'scripts/network-package/maintenance.sh', 'scripts/network-package/operator.sh',
    'scripts/network-package/local.deskremote.network.plist', 'scripts/network-package/local.deskremote.operator.plist',
    'scripts/mac-installer/distribution.py', 'scripts/mac-installer/test-components.py',
    'scripts/mac-installer/test-maintenance.py', 'scripts/mac-installer/welcome.html',
    'scripts/mac-installer/conclusion.html',
]


def private_inputs():
    for pattern in ('Sources/*/*.swift', 'Tests/*/*.swift', 'Sources/DeskWindows/*.cs',
                    'Sources/DeskWindows/*.csproj', 'Sources/DeskWindows/Tests/*.cs',
                    'Sources/DeskWindows/Tests/*.csproj'):
        matches = list(ROOT.glob(pattern))
        require(matches, '缺少桌面源文件 ' + pattern)
        yield from matches
    for name in sources:
        yield ROOT / name
    # No recursive scan of local/. In particular exclude enrollment tickets, CA files,
    # user configuration, test databases, logs, previous packages and standalone VPN installers.
    for name, expected in mac_assets.items():
        path = ROOT / 'local/vendor' / name
        require(digest(path) == expected, name + ' 与指定 Mac 版本不符')
        yield path
    for name, expected in upstream.items():
        path = ROOT / 'local' / ('windows-vendor' if name.endswith('.zip') else 'direct-win') / name
        require(digest(path) == expected, name + ' 与指定 Windows 版本不符')
        yield path
    for folder, platform, ext in [('direct-mac', 'macos', ''), ('direct-win', 'windows', '.exe')]:
        base = ROOT / 'local' / folder
        checks['verify_network'](base, platform)
        for name in ('direct-only.sha256', 'tailscaled' + ext, 'tailscale' + ext):
            yield base / name
    license_file = ROOT / 'local/direct-mac/LICENSE'
    require(digest(license_file) == upstream['LICENSE'], 'Mac 网络组件声明不匹配')
    yield license_file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    args.directory.mkdir(parents=True, exist_ok=True)
    name = f"DeskRemote-{checks['version']()}-PRIVATE-build-inputs.zip"
    target = args.directory / name
    require(not target.exists() and not target.is_symlink(), '请使用空目录，避免覆盖旧的签名材料。')
    with tempfile.TemporaryDirectory(dir=args.directory) as folder:
        temp = Path(folder) / name
        listed = {}
        with zipfile.ZipFile(temp, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=5) as output:
            for path in sorted(private_inputs()):
                entry = path.relative_to(ROOT).as_posix()
                require(path.resolve() == path and path.is_file() and entry not in listed, '不支持的输入文件 ' + entry)
                listed[entry] = digest(path)
                output.write(path, entry)
            output.writestr('BUILD-INPUTS.sha256', ''.join(f'{v}  {k}\n' for k, v in listed.items()))
        with zipfile.ZipFile(temp, 'r') as archive:
            for entry, expected in listed.items():
                result = hashlib.sha256()
                with archive.open(entry) as fp:
                    for block in iter(lambda: fp.read(1024 * 1024), b''):
                        result.update(block)
                require(result.hexdigest() == expected, '写入后校验失败 ' + entry)
        os.replace(temp, target)
    checksum = digest(target) + '  ' + name + '\n'
    target.with_suffix('.zip.sha256').write_text(checksum)
    print('Verified', len(listed), 'desktop build inputs. Private engineering material only.')
    print(checksum, end='')


if __name__ == '__main__':
    main()

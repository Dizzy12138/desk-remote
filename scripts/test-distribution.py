"""Test payload read-back and failure paths with fixtures only. No signing identity or service."""
from pathlib import Path
import plistlib
from unittest.mock import patch
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
from zipfile import ZipFile

scripts = Path(__file__).resolve().parent
verify = runpy.run_path(str(scripts / "verify-distribution.py"))


def reject(function, *args):
    try:
        function(*args)
    except SystemExit:
        return
    raise AssertionError(f"{function.__name__} accepted an invalid fixture")


def pe():
    data = bytearray(512)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 0x3c, 128)
    data[128:134] = b"PE\0\0\x64\x86"
    data[152:154] = b"\x0b\x02"
    return data


with tempfile.TemporaryDirectory(prefix="desk-distribution-") as folder:
    root = Path(folder)
    assets = root / "assets"
    assets.mkdir()
    exe = root / "client.exe"
    win = verify["verify_windows"]
    data = pe()
    for name in set(verify["WIN_ASSETS"]) | {"tailscale.exe", "tailscaled.exe",
                                             "network-hashes.json", "THIRD-PARTY.txt"}:
        content = name.encode() + b"x" * 5000
        (assets / name).write_bytes(content)
        data += b"\0Desk.Install." + name.encode() + b"\0" + struct.pack("<I", len(content)) + content
    exe.write_bytes(data)
    win(exe, assets, False)
    reject(win, exe, assets, True)  # unsigned
    reject(win, exe, None, False)  # single-file resources leaked into the MSI binary
    struct.pack_into("<II", data, 128 + 24 + 112 + 32, len(data), 16)
    exe.write_bytes(data)
    reject(win, exe, assets, True)  # certificate table past end of file
    data += struct.pack("<IHHQ", 16, 0x200, 2, 0)
    exe.write_bytes(data)
    win(exe, assets, True)  # only structural checks here; SignTool checks trust
    exe.write_bytes(data + b"\0Desk.Install.enrollment.json\0")
    reject(win, exe, assets, True)
    exe.write_bytes(data)
    with (assets / "wintun.dll").open("r+b") as driver:
        driver.seek(4900)
        driver.write(b"y")
    reject(win, exe, assets, True)  # same prefix and size but altered bytes
    reject(verify["verify_win_assets"], assets)

    app, network, expanded = root / "app", root / "network", root / "expanded"
    app.mkdir()
    network.mkdir()
    (app / "controller").write_bytes(b"controller")
    (network / "driver").write_bytes(b"network")
    (app / "link").symlink_to("controller")
    for pkg, payload, hooks in (("DeskNetwork.pkg", network, "network-package"),
                                ("DeskRemoteApp.pkg", app, "host-package")):
        shutil.copytree(payload, expanded / pkg / "Payload", symlinks=True)
        shutil.copytree(scripts / hooks, expanded / pkg / "Scripts")
    package = verify["verify_mac_package"]
    metadata = expanded / "DeskRemoteApp.pkg/PackageInfo"
    bundle = '<bundle id="com.deskremote.app"/>'
    valid = f'''<pkg-info identifier="com.deskremote.app" install-location="/Applications" relocatable="false">
      <bundle id="com.deskremote.app" path="./Desk Remote.app"/>
      <bundle-version>{bundle}</bundle-version><upgrade-bundle>{bundle}</upgrade-bundle>
      <strict-identifier><bundle id="vendor.app"/></strict-identifier><relocate/></pkg-info>'''
    for malformed in (valid.replace('<strict-identifier>', '<strict-identifier>' + bundle),
                      valid.replace('<relocate/>', '<relocate>' + bundle + '</relocate>'),
                      valid.replace('upgrade-bundle', 'update-bundle'),
                      valid.replace('/Applications', '/tmp')):
        metadata.write_text(malformed)
        reject(package, expanded, app, network)
    metadata.write_text(valid)
    package(expanded, app, network)
    # Shipped hooks must be the staged copies with this release written in.
    stage_hooks = runpy.run_path(str(scripts / "mac-installer/stage-scripts.py"))["stage"]
    hooks = root / "hooks"
    for part in ("host-package", "network-package"):
        stage_hooks(scripts / part, hooks / part, "1.0.1", "1001")
    reject(package, expanded, app, network, hooks)
    for pkg, part in (("DeskNetwork.pkg", "network-package"), ("DeskRemoteApp.pkg", "host-package")):
        shutil.rmtree(expanded / pkg / "Scripts")
        shutil.copytree(hooks / part, expanded / pkg / "Scripts")
    package(expanded, app, network, hooks)
    (network / "driver").chmod(0o755)
    reject(package, expanded, app, network, hooks)
    (network / "driver").chmod(0o644)
    (expanded / "DeskRemoteApp.pkg/Scripts/postinstall").write_bytes(b"changed")
    reject(package, expanded, app, network, hooks)
    for name, (identifier, version, _) in verify["MAC_APPS"].items():
        contents = app / (name + ".app/Contents")
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleShortVersionString=version, CFBundleIdentifier=identifier, CFBundleExecutable=name)))
        (contents / "MacOS" / name).write_bytes(b"same version, different program")
    check_apps = verify["verify_mac_apps"]
    reject(check_apps, app)
    reject(check_apps, app, False)
    def test_digest(path):
        if path.name == "Sunshine":
            return verify["TEST_SUNSHINE_SHA256"]
        return verify["MAC_APPS"][path.name][2]

    with patch.dict(check_apps.__globals__, digest=test_digest), patch.dict("os.environ", DESK_BUILD_MODE="test"):
        reject(check_apps, app)
        reject(check_apps, app, True)
        check_apps(app, False)

    report = root / "notary.json"
    for status in ('{}', '{"status":"Invalid"}', '{"status":"In Progress"}'):
        report.write_text(status)
        reject(verify["verify_notary"], report)
    report.write_text('{"status":"Accepted"}')
    verify["verify_notary"](report)

    # Run the real publishing sequence against isolated stand-ins. The previous
    # artifacts must remain untouched on a verification warning, even at the last MSI.
    local = root / "scripts"
    local.mkdir()
    for name in ("build-windows.sh", "build-mac.sh", "package-mac.sh", "desktop-origin.py"):
        shutil.copy2(scripts / name, local / name)
    for name in ("verify-direct-network.py", "verify-distribution.py", "package-notices.py"):
        (local / name).write_text("# Stand-in. No network calls.\n")
    for name in ("Sunshine.zip", "Moonlight.zip"):
        with ZipFile(assets / name, "w") as archive:
            archive.writestr("fixture", b"x")
    (assets / "direct-only.sha256").write_bytes(b"x")

    def tool(name, script):
        path = root / name
        path.write_text("#!/bin/bash\nset -eu\n" + script)
        path.chmod(0o700)
        return str(path)

    signing = tool("test-sign", r"""
echo "$*" >> "$TRACE"
if [[ "$1" == verify && "${!#}" == *".msi" ]]; then exit 2; fi
""")
    dotnet = tool("test-dotnet", r"""
action="$1"
while [[ "$1" != -o ]]; do shift; done
mkdir -p "$2"
if [[ "$action" == publish ]]; then
    echo fixture > "$2/Desk Remote.exe"
else
    echo fixture > "$2/fixture.msi"
fi
""")
    env = dict(PATH=str(Path(sys.executable).parent) + ":/usr/bin:/bin", TMPDIR=folder, HOME=folder,
               TRACE=str(root / "trace"), DESK_BUILD_MSI="1", DESK_DOTNET=dotnet,
               DESK_WINDOWS_NETWORK_DIR=str(assets), DESK_WINDOWS_VENDOR=str(assets),
               DESK_WINDOWS_OUTPUT=str(exe), DESK_WINDOWS_MSI_OUTPUT=str(root / "client.msi"),
               DESK_SIGNTOOL=signing, DESK_CERT_SHA1="0" * 40)
    result = subprocess.run(["/bin/bash", str(local / "build-windows.sh")], env=env, capture_output=True)
    assert result.returncode != 0 and b"DESK_DEFAULT_SERVER" in result.stderr
    assert not (root / "trace").exists() and exe.read_bytes() == data
    env.update(DESK_DEFAULT_SERVER="https://desk.example.invalid")
    result = subprocess.run(["/bin/bash", str(local / "build-windows.sh")], env=env, capture_output=True)
    assert result.returncode == 2, result.stderr
    log = (root / "trace").read_text()
    assert "verify /pa /all /tw " in log and log.rstrip().endswith("fixture.msi")
    assert exe.read_bytes() == data and not (root / "client.msi").exists()

    # Invalid identities and stale bundles must be rejected before native signing or build tools.
    env.update(DESK_BUILD_MODE="release", DESK_VENDOR_DIR=str(assets), DESK_APP_OUTPUT=str(app),
               DESK_CODESIGN_IDENTITY="Developer ID Application: Fixture (ABCDEFGHIJ)",
               DESK_INSTALLER_IDENTITY="Developer ID Installer: Other (KLMNOPQRST)",
               DESK_NOTARY_PROFILE="fixture")
    for script, reason in (("package-mac.sh", "同一 Developer ID"), ("build-mac.sh", "全新应用目录")):
        result = subprocess.run(["/bin/bash", str(local / script)], env=env, capture_output=True)
        assert result.returncode and reason.encode() in result.stderr, result.stderr

print("Desktop distribution checks passed")

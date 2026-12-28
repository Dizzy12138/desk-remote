"""Read back the exact desktop artifacts that are going to be distributed. Never execute them."""
import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import sys
import xml.etree.ElementTree as ET
import zipfile

SCRIPTS = Path(__file__).resolve().parent
# Official release assets and their provenance are listed in docs/distribution-checks.md.
WIN_ASSETS = {
    "Sunshine.zip": "233008e46f4c0e501a586cbfd6c4fd4a4c0d414a0b5fc7f13c070eb92ec3824b",
    "Moonlight.zip": "6f91d268b41ed5ca8066d9d7578dc403b8db190991ff48f00b1700465f8f7ebf",
    "wintun.dll": "e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce",
    "WINTUN-LICENSE.txt": "183adac21e7d96c508c8fd34d394b7b6708bc81564ad1bad61ab66143a008cd2",
    "LICENSE": "a7ca6186a7963a0a60740f6047760eecd7a0234e8c38bd7e1e0bbcb324bda45b",
}
# Digest of Contents/MacOS/<name>. Moonlight 6.2.0 is a universal (x86_64 + arm64)
# binary. The pinned Sunshine is the arm64-only official build, so an Intel Mac can
# control other devices but cannot host (the app detects this at runtime).
MAC_APPS = {
    "Moonlight": ("com.moonlight-stream.Moonlight", "6.2.0",
                  "4e4feb8e42db03127a8a2d85b11f431868b4be196303328dde8be4c5e79cf64d"),
    "Sunshine": ("dev.lizardbyte.app.Sunshine", "2026.914.233613",
                 "29a1ae3cd6f4ad2dacd7bd5bb040af0e76b6ca955e8e97e05eb28c1b18589e63"),
}
# Official disk images the apps above are copied from (scripts/fetch-mac-vendor.sh).
# Sunshine also publishes Sunshine-macOS-x86_64.dmg
# (764b11674babac0cd838c2883359207a481c462f355ccbfd1ec91f6d44672101, executable
# 3cbb774685bcc5ed6e8edfa24d6bbc2527bfd8fff6c8f67355e7a7cd69de340c); it is not bundled.
MAC_DOWNLOADS = {
    "Moonlight": ("https://github.com/moonlight-stream/moonlight-qt/releases/download/v6.2.0/Moonlight-6.2.0.dmg",
                  "43617e5210d53968fcfb4a46526d1625a9056c6fe97e731673c31193dae776fc"),
    "Sunshine": ("https://github.com/SunshineStream/Sunshine/releases/download/v2026.914.233613/Sunshine-macOS-arm64.dmg",
                 "795f03a389c5726f9a7b15f501dc1ddf204b442cae565859ac83aae027a9e07c"),
}


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def verify_win_assets(assets, verify_dir=None):
    for name, expected in WIN_ASSETS.items():
        if digest(assets / name) != expected:
            raise SystemExit(f"{name} 与已核对的上游版本不符")
    if verify_dir:
        # The pinned Sunshine lite release has a stale, out-of-bounds PE certificate
        # directory. It is authenticated by its official ZIP digest, not Authenticode.
        print("注意：官方 Sunshine lite 的 PE 签名表越界。已核对官方 ZIP 摘要，不能声称内层签名有效。", file=sys.stderr)
        with zipfile.ZipFile(assets / "Moonlight.zip") as archive:
            archive.extract("Moonlight.exe", verify_dir)


def verify_pe(data, signed):
    # Explicitly require x64 PE32+, not just an .exe suffix. SignTool verifies the
    # chain and timestamp separately. Here we catch missing/truncated signatures.
    header = struct.unpack_from("<I", data, 0x3c)[0]
    if (data[:2] != b"MZ" or data[header:header+6] != b"PE\0\0\x64\x86"
            or data[header+24:header+26] != b"\x0b\x02"):
        raise SystemExit("Windows 程序必须为 x64 PE32+")
    if signed:
        offset, size = struct.unpack_from("<II", data, header + 24 + 112 + 4 * 8)
        if not offset or size < 8 or offset + size > len(data):
            raise SystemExit("PE 签名表缺失或越界")
        length, revision, kind = struct.unpack_from("<IHH", data, offset)
        if not 8 < length <= size or revision != 0x200 or kind != 2:
            raise SystemExit("PE 签名结构错误")


def verify_windows(exe, assets, release):
    with exe.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        verify_pe(data, release)
        names = set() if assets is None else {p.name for p in assets.iterdir()}
        # 2.0 packages carry the WebRTC media program instead of the 1.x components.
        required = {"DeskRTC.exe", "THIRD-PARTY.txt"} if "DeskRTC.exe" in names else set(WIN_ASSETS) | {"tailscale.exe", "tailscaled.exe", "LICENSE",
                                     "network-hashes.json", "THIRD-PARTY.txt"}
        optional = set() if release else {"certificate.pem", "enrollment.json"}
        if assets is not None and not required <= names <= required | optional:
            raise SystemExit("Windows 内嵌组件清单缺项或夹带了其他文件")
        actual = {m[1].decode("ascii") for m in re.finditer(rb"Desk\.Install\.([ -~]{1,160})\x00", data)}
        if actual != names:
            raise SystemExit("Windows 成品内嵌资源名与本次构建不符")
        for name in names:
            # Uncompressed .NET EmbeddedResource records are length-prefixed.
            # The metadata name alone can survive incremental publishes with stale bytes.
            path = assets / name
            size = path.stat().st_size
            with path.open("rb") as source:
                prefix = struct.pack("<I", size) + source.read(4096)
            start = data.find(prefix)
            if not size or start < 0 or hashlib.sha256(
                    memoryview(data)[start+4:start+4+size]).hexdigest() != digest(path):
                raise SystemExit(f"Windows 成品中 {name} 缺失或内容不匹配")


TEST_SUNSHINE_SHA256 = "8bc3c555eeb61171219f1b8143596d70b3e86377378d1cb16f7006f44b26d65f"


def verify_mac_apps(vendor, release=True):
    for name, (identifier, version, expected) in MAC_APPS.items():
        contents = vendor / (name + ".app") / "Contents"
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        # Only the isolated test package can use our ad-hoc, patched Sunshine.
        # Release and independent candidate checks continue requiring the official digest.
        allowed = {expected}
        if name == "Sunshine" and not release:
            allowed.add(TEST_SUNSHINE_SHA256)
        if (info.get("CFBundleIdentifier") != identifier or info.get("CFBundleExecutable") != name
                or info.get("CFBundleShortVersionString") != version
                or digest(contents / "MacOS" / name) not in allowed):
            raise SystemExit(f"{name} 的应用标识、版本或程序摘要与核对版本不符")


def tree(root):
    entries = {}
    if not root.is_dir():
        raise SystemExit(f"安装包缺少 {root.name}")
    for path in root.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            value = ("link", os.readlink(path))
        elif stat.S_ISREG(mode):
            value = ("file", mode & 0o111, digest(path))
        elif stat.S_ISDIR(mode):
            continue
        else:
            raise SystemExit(f"安装包包含异常类型：{path.name}")
        entries[path.relative_to(root)] = value
    return entries


def verify_mac_destination(package_info):
    """Validate decisions PackageKit makes before running the migration scripts."""
    root = ET.parse(package_info).getroot()
    identifier = "com.deskremote.app"
    bundle = "bundle[@id='com.deskremote.app']"
    if (root.get("identifier") != identifier or root.get("install-location") != "/Applications"
            or root.get("relocatable") != "false"
            or [b.get("path") for b in root.findall(bundle)] != ["./Desk Remote.app"]
            or root.find("upgrade-bundle/" + bundle) is None
            or root.find("bundle-version/" + bundle) is None
            or root.find("strict-identifier/" + bundle) is not None
            or root.find("relocate/" + bundle) is not None):
        raise SystemExit("安装路径、旧版标识迁移或原子替换策略异常，可能生成重复的 Desk Remote.app")


def verify_mac_package(expanded, app, network, hooks=None):
    """hooks: the directory holding the staged host-package and network-package scripts
    (with the release version written in by mac-installer/stage-scripts.py)."""
    verify_mac_destination(expanded / "DeskRemoteApp.pkg/PackageInfo")
    hooks = SCRIPTS if hooks is None else hooks
    parts = {"DeskRemoteApp.pkg": (app, "host-package"), "DeskNetwork.pkg": (network, "network-package")}
    if {p.name for p in expanded.glob("*.pkg")} != set(parts):
        raise SystemExit("Mac 安装包子包清单不匹配")
    for name, (payload, scripts) in parts.items():
        for directory, expected in (("Payload", payload), ("Scripts", hooks / scripts)):
            if tree(expanded / name / directory) != tree(expected):
                raise SystemExit(f"{name} 的 {directory} 与当前构建不一致")


def verify_notary(report):
    result = json.loads(report.read_bytes())
    if result.get("status") != "Accepted":
        raise SystemExit("Apple 公证未获接受，请检查提交记录 " + str(result.get("id", "")))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="check", required=True)
    win_assets = commands.add_parser("windows-assets")
    win_assets.add_argument("assets", type=Path)
    win_assets.add_argument("--verify-dir", type=Path)
    windows = commands.add_parser("windows-exe")
    windows.add_argument("exe", type=Path)
    windows.add_argument("--assets", type=Path)
    windows.add_argument("--mode", choices=("release", "test"), required=True)
    apps = commands.add_parser("mac-apps")
    apps.add_argument("vendor", type=Path)
    apps.add_argument("--mode", choices=("release", "test"), default="release")
    commands.add_parser("mac-notary").add_argument("report", type=Path)
    mac = commands.add_parser("mac-package")
    for param in ("expanded", "app", "network"):
        mac.add_argument(param, type=Path)
    mac.add_argument("--hooks", type=Path)
    downloads = commands.add_parser("mac-downloads", help="print name, URL and SHA-256 of each pinned disk image")
    args = vars(parser.parse_args())
    if "mode" in args:
        args["release"] = args.pop("mode") == "release"
    def print_downloads():
        for name, (url, sha) in MAC_DOWNLOADS.items():
            print(name, url, sha, MAC_APPS[name][2])
    action = {"windows-assets": verify_win_assets, "windows-exe": verify_windows, "mac-notary": verify_notary,
              "mac-apps": verify_mac_apps, "mac-package": verify_mac_package, "mac-downloads": print_downloads}
    action[args.pop("check")](**args)

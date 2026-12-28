"""Build one notice file for the Mac app, Windows single-file app and MSI."""
import argparse
from contextlib import ExitStack
import gzip
import json
from hashlib import sha256
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile
import tempfile
from urllib.parse import urlsplit
import zipfile

ROOT = Path(__file__).resolve().parent

# Samples from the upstream tags in THIRD-PARTY.txt, hashed as committed.
# None means a required submodule file, not a claim that all dependencies are complete.
SOURCE_FILES = {
    "Sunshine": {
        "CMakeLists.txt": "da41f1237182d420d8d8d47b9383b242af729d07ae436168d314baafe15f810e",
        "src/video.cpp": "e023cb06847526a3589b9f4fbe20c8f8a68209ceeac422c26a98e7b57934ba60",
        "third-party/build-deps/package-lock.cmake": None,
        "third-party/moonlight-common-c/src/Limelight.h": None,
    },
    "Moonlight": {
        "app/app.pro": "e429b4d8905336df119e86fd48abfa90174beb6590c0743beb58c46cbb1e73f7",
        "app/main.cpp": "233c82f4e0ee95abd25dac3560049554dbbfda90680f5b06e3984a434df4ded5",
        "moonlight-common-c/moonlight-common-c/src/Limelight.h": None,
    },
}


# SHA-256 of path, Git file kind/executable bit, and SHA-256 of the exact bytes of
# every tracked file in the release commit and all recursively pinned submodules.
# The archive SHA-256 is separate: compression, owner and mtime may differ.
SOURCE_TREES = {
    "Sunshine": (26265, "f011ef1c72657019467578acb2caf86ed65a9da76db94f8f1f4df0da9c3eeb7a"),
    "Moonlight": (511, "4d855d06846ecc8674ed5c8e789ad770403ef0fd118943977157dd1a88d76cf8"),
}
MAX_FILE = 256 * 1024 * 1024
MAX_TOTAL = 3 * 1024 * 1024 * 1024


def fingerprint(files):
    rows = [[key, *value] for key, value in sorted(files.items())]
    return len(rows), sha256(json.dumps(rows, separators=(",", ":")).encode()).hexdigest()


def source_tree(component, archive):
    """Hash the entire archive without ever extracting entries or following links."""
    required = SOURCE_FILES[component]
    is_zip = zipfile.is_zipfile(archive)
    files, links = {}, {}
    total = 0
    try:
        with ExitStack() as stack:
            if is_zip:
                package = stack.enter_context(zipfile.ZipFile(archive))
            else:
                # A streaming tar reader alone may stop at the tar footer without ever
                # checking the gzip trailer. Read through to EOF and check its CRC too.
                raw = stack.enter_context(Path(archive).open("rb"))
                compressed = raw.peek(2)[:2] == b"\x1f\x8b"
                if compressed:
                    raw = stack.enter_context(gzip.GzipFile(fileobj=raw, mode="rb"))
                package = stack.enter_context(tarfile.open(fileobj=raw, mode="r|" if compressed else "r|*",
                                                           ignore_zeros=True, bufsize=128 * 1024))
            for item in package.infolist() if is_zip else package:
                name = item.filename if is_zip else item.name
                name = name.removeprefix("./")
                directory = item.is_dir() if is_zip else item.isdir()
                mode = item.external_attr >> 16 if is_zip else item.mode
                size = item.file_size if is_zip else item.size
                if directory and (size or mode & 0o6000 or (is_zip and stat.S_IFMT(mode) not in (0, stat.S_IFDIR))):
                    raise SystemExit(f"{component} 源码目录记录无效")
                if directory and name in ("", "."):
                    continue
                parts = name.removesuffix("/").split("/")
                if ("\\" in name or ":" in name or any(p.casefold() in ("", ".", "..", ".git") for p in parts)
                        or re.search(r"[\x00-\x1f\x7f]", name)):
                    raise SystemExit(f"{component} 源码路径无效")
                if directory:
                    continue
                regular = stat.S_IFMT(mode) in (0, stat.S_IFREG) if is_zip else item.isfile()
                symlink = stat.S_ISLNK(mode) if is_zip else item.issym()
                total += size
                if (not (regular or symlink) or not 0 <= size <= MAX_FILE or total > MAX_TOTAL
                        or name in files or len(files) >= 150_000 or name.endswith("/") or mode & 0o6000):
                    raise SystemExit(f"{component} 源码文件无效或重复：{name}")
                if symlink and not is_zip:
                    if size:
                        raise SystemExit(f"{component} 源码链接记录无效")
                    data = item.linkname.encode("utf-8")
                else:
                    with (package.open(item) if is_zip else package.extractfile(item)) as entry:
                        data = entry.read()
                    if len(data) != size:
                        raise SystemExit(f"{component} 源码文件截断：{name}")
                if symlink:
                    links[name] = data.decode("utf-8")
                elif data.startswith(b"version https://git-lfs.github.com/spec/v1\n"):
                    raise SystemExit(f"{component} 源码归档未展开 Git LFS：{name}")
                files[name] = ("120000" if symlink else "100755" if mode & 0o111 else "100644",
                               sha256(data).hexdigest())
    except (tarfile.TarError, zipfile.BadZipFile, EOFError, OSError, UnicodeError) as error:
        raise SystemExit(f"{component} 源码归档无法读取") from error

    # Permit the conventional single release directory, never a second tree or extra siblings.
    roots = {path.split("/", 1)[0] for path in files}
    prefix = next(iter(roots)) + "/" if len(roots) == 1 else ""
    normalized = {name.removeprefix(prefix): entry for name, entry in files.items()}
    for name, target in links.items():
        if not target or target.startswith("/") or ":" in target or "\\" in target:
            raise SystemExit(f"{component} 源码中有无效链接")
        parent = name.removeprefix(prefix).split("/")[:-1]
        for part in target.split("/"):
            if part == "..":
                if not parent:
                    raise SystemExit(f"{component} 源码中的链接越界")
                parent.pop()
            elif part not in ("", "."):
                parent.append(part)
        if "/".join(parent) not in normalized:
            raise SystemExit(f"{component} 源码链接缺失目标：{name}")
    for name, expected in required.items():
        if (name not in normalized or normalized[name][0] == "120000"
                or normalized[name][1] == sha256(b"").hexdigest()):
            raise SystemExit(f"{component} 源码或子模块不完整：{name}")
        if expected and normalized[name][1] != expected:
            raise SystemExit(f"{component} 源码与随包版本不符：{name}")
    return fingerprint(normalized)


def verify_source_files(component, archive):
    if source_tree(component, archive) != SOURCE_TREES[component]:
        raise SystemExit(f"{component} 递归源码目录与指定版本不符，请核对文件、执行权限及子模块")


def source(component, directory):
    prefix = f"DESK_{component.upper()}_SOURCE"
    url = os.getenv(prefix + "_URL", "")
    expected = os.getenv(prefix + "_SHA256", "").lower()
    parsed = urlsplit(url)
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username is not None
            or parsed.query or parsed.fragment or re.search(r"[\x00-\x20\x7f]", url)):
        raise SystemExit(f"{prefix}_URL 需要可长期下载的 HTTPS 源码地址，不能含凭据或临时参数")
    if not re.fullmatch("[0-9a-f]{64}", expected):
        raise SystemExit(f"请提供已核对版本的源码归档校验值 {prefix}_SHA256")
    archive = directory / component
    subprocess.run(["curl", "-q", "--proto", "=https", "--proto-redir", "=https", "-fsSL",
                    "--max-time", "1200", "--max-filesize", str(MAX_TOTAL), "--output", str(archive), url], check=True)
    digest = sha256()
    with archive.open("rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != expected:
        raise SystemExit(f"{component} 源码归档 SHA-256 校验失败")
    verify_source_files(component, archive)
    return f"{component} source: {url}\nSHA-256: {expected}"


def rtc_notices(components):
    """2.0 packages hold no GPL program: the media process lists its own libraries (rtc-win/notices.py)."""
    parts = ["Desk Remote Third-Party Open-Source Notices\n===========================================",
             components.read_text(encoding="utf-8"),
             "Microsoft Edge WebView2 SDK\n" + (ROOT / "licenses/WebView2.txt").read_text(encoding="utf-8")]
    return "\n\n".join(parts)


def notices(release):
    parts = [(ROOT / "THIRD-PARTY.txt").read_text(encoding="utf-8")]
    if release:
        email = os.getenv("DESK_SOURCE_CONTACT", "")
        if not re.fullmatch(r"[^\s@]+@[^\s@]+\.[^\s@]+", email):
            raise SystemExit("请用 DESK_SOURCE_CONTACT 提供源码获取联系邮箱")
        parts.append(f"Source distribution contact: {email}")
        with tempfile.TemporaryDirectory() as dest:
            for name in ("Sunshine", "Moonlight"):
                parts.append(source(name, Path(dest)))
    else:
        parts.append("Internal test build. Distribution source archives have not been verified.")
    for name in ("Tailscale", "GPL-3.0"):
        parts.append((ROOT / "licenses" / (name + ".txt")).read_text(encoding="utf-8"))
    return "\n\n".join(parts)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("release", "test"))
    parser.add_argument("output", type=Path)
    parser.add_argument("--rtc", type=Path, help="notices of DeskRTC.exe, for a 2.0 package")
    args = parser.parse_args()
    text = rtc_notices(args.rtc) if args.rtc else notices(args.mode == "release")
    args.output.write_bytes(text.encode("utf-8"))

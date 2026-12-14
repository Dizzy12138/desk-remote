#!/usr/bin/env python3
"""Collect immutable upstream Git objects, then build and inspect desktop source archives offline."""
import argparse
import configparser
import gzip
from hashlib import sha1, sha256
import io
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
DEFAULT = HERE.parent / "local" / "validation-1.0.1" / "source-archives"
CHECKS = runpy.run_path(str(HERE / "package-notices.py"))
# Exact commits behind the upstream tags, not mutable branch names.
PROJECTS = {
    "Sunshine": ("SunshineStream/Sunshine", "v2026.914.233613", "63d35f702ee9e362e43263742981836ec0710384"),
    "Moonlight": ("moonlight-stream/moonlight-qt", "v6.2.0", "de2467e433821664cdd2224aad8c89a625be1ad9"),
}


def git(repo, *command, online=False, stream=False):
    """Never use global credential helpers, identity, hooks, filters, or a checked-out tree."""
    env = dict(PATH=os.defpath, HOME=str(repo.parent / "empty-home"), GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0", GIT_NO_REPLACE_OBJECTS="1",
               GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="https" if online else "")
    args = [shutil.which("git") or "git", "-c", "credential.helper=", "-c", "core.hooksPath=" + os.devnull,
            "-c", "http.followRedirects=false", "--git-dir", str(repo), *command]
    if stream:
        return subprocess.Popen(args, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    return subprocess.run(args, env=env, check=True, stdout=subprocess.PIPE, timeout=300).stdout


def require_repo(root, slug, commit, fetch):
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*", slug):
        raise SystemExit("Submodule must be a public GitHub repository")
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise SystemExit("Invalid Git object ID")
    repo = root / "bare" / commit
    if not repo.exists():
        if not fetch:
            raise SystemExit(f"Missing offline source for {slug} {commit}. Run fetch first.")
        repo.parent.mkdir(parents=True, exist_ok=True)
        print("Fetching", slug, commit, flush=True)
        with tempfile.TemporaryDirectory(dir=repo.parent) as temp:
            stage = Path(temp) / "objects.git"
            git(stage, "init", "--quiet", "--bare", "--template=")
            git(stage, "fetch", "--quiet", "--depth=1", "--no-tags", "--no-recurse-submodules",
                f"https://github.com/{slug}.git", commit + ":refs/heads/source", online=True)
            stage.rename(repo)
    if repo.is_symlink() or git(repo, "rev-parse", "--verify", commit + "^{commit}").decode().strip() != commit:
        raise SystemExit(f"Unverified repository {slug}")
    return repo


def tree(root, slug, commit, fetch=False, prefix="", level=0):
    if level > 10:
        raise SystemExit("Unexpectedly deep submodule nesting")
    repo = require_repo(root, slug, commit, fetch)
    entries = git(repo, "ls-tree", "-rz", commit).split(b"\0")
    files = []
    links = []
    for entry in entries:
        if not entry:
            continue
        info, raw_name = entry.split(b"\t", 1)
        mode, kind, oid = info.decode("ascii").split()
        name = raw_name.decode("utf-8")
        if "\\" in name or any(p.lower() in ("", ".", "..", ".git") for p in name.split("/")):
            raise SystemExit(f"Unsafe Git path {name!r}")
        if kind == "commit" and mode == "160000":
            links.append((name, oid))
        elif kind == "blob" and mode in ("100644", "100755", "120000"):
            files.append((prefix + name, mode, oid))
        else:
            raise SystemExit(f"Unsupported Git mode for {name}")
    yield prefix, slug, commit, repo, files
    if links:
        config = configparser.ConfigParser(interpolation=None)
        config.read_string(git(repo, "show", commit + ":.gitmodules").decode())
        urls = {config[section]["path"]: config[section]["url"] for section in config.sections()}
        for path, oid in links:
            url = urls.get(path, "")
            if not url.startswith("https://github.com/"):
                raise SystemExit(f"Unsupported submodule origin for {prefix + path}")
            child = url.removeprefix("https://github.com/").removesuffix(".git")
            yield from tree(root, child, oid, fetch, prefix + path + "/", level + 1)


def inspect(root, component, fetch=False):
    slug, _, commit = PROJECTS[component]
    projects = list(tree(root, slug, commit, fetch))
    metadata = [{"path": p or ".", "repository": s, "commit": c, "files": len(f)} for p, s, c, _, f in projects]
    print(component, "repositories:", len(metadata), "files:", sum(x["files"] for x in metadata))
    return projects, metadata


def blobs(repo, files):
    """Read tracked blobs directly, never working tree files, custom archive filters or hooks."""
    with git(repo, "cat-file", "--batch", stream=True) as process:
        try:
            for path, mode, oid in files:
                process.stdin.write(oid.encode("ascii") + b"\n")
                process.stdin.flush()
                header = process.stdout.readline().split()
                if len(header) != 3 or header[0].decode() != oid or header[1] != b"blob":
                    raise SystemExit(f"Missing source blob {path}")
                size = int(header[2])
                if not 0 <= size <= CHECKS["MAX_FILE"]:
                    raise SystemExit(f"Unexpected source file size for {path}")
                data = process.stdout.read(size)
                if len(data) != size or process.stdout.read(1) != b"\n":
                    raise SystemExit(f"Truncated source file {path}")
                # SHA-1 is only the upstream Git object identifier. The independent
                # release fingerprint covers every file using SHA-256.
                blob = sha1(f"blob {size}\0".encode(), usedforsecurity=False)
                blob.update(data)
                if blob.hexdigest() != oid:
                    raise SystemExit(f"Invalid source blob {path}")
                if data.startswith(b"version https://git-lfs.github.com/spec/v1\n"):
                    raise SystemExit(f"Unresolved Git LFS pointer {path}")
                yield path, mode, data
        finally:
            process.stdin.close()
            process.stdout.close()
        if process.wait() != 0:
            raise SystemExit(f"Unable to read Git objects in {repo.name}")


def write_archive(target, projects):
    """Stable metadata, no clock, owner, local path, remote configuration or Git history in the result."""
    with target.open("wb") as output, gzip.GzipFile(filename="", mode="wb", compresslevel=6, mtime=0,
                                                      fileobj=output) as compressed:
        with tarfile.open(mode="w|", fileobj=compressed, format=tarfile.PAX_FORMAT) as archive:
            for _, _, _, repo, files in projects:
                for name, mode, data in blobs(repo, files):
                    item = tarfile.TarInfo(name)
                    if mode == "120000":
                        item.type = tarfile.SYMTYPE
                        item.linkname = data.decode("utf-8")
                        item.mode = 0o777
                        archive.addfile(item)
                    else:
                        item.mode = 0o755 if mode == "100755" else 0o644
                        item.size = len(data)
                        archive.addfile(item, io.BytesIO(data))


def verify(component, path, expected=None):
    if not path.is_file() or path.is_symlink():
        raise SystemExit(f"Not an archive file: {path}")
    digest = sha256()
    with path.open("rb") as archive:
        for block in iter(lambda: archive.read(1024 * 1024), b""):
            digest.update(block)
    actual = digest.hexdigest()
    if expected is not None and expected.lower() != actual:
        raise SystemExit(f"{component} archive SHA-256 mismatch")
    CHECKS["verify_source_files"](component, path)
    return actual


def build(root, component):
    projects, metadata = inspect(root, component)
    slug, tag, commit = PROJECTS[component]
    filename = f"{component}-{tag}-source.tar.gz"
    with tempfile.TemporaryDirectory(dir=root) as working:
        temp = Path(working)
        candidate = temp / filename
        write_archive(candidate, projects)
        checksum = verify(component, candidate)
        report = {"repository": slug, "tag": tag, "commit": commit, "sha256": checksum, "archive": filename,
                  "sourceTreeSHA256": CHECKS["SOURCE_TREES"][component][1], "sources": metadata,
                  "reviewFiles": [name for _, _, _, _, files in projects for name, _, _ in files
                                  if name.lower().endswith((".dll", ".exe", ".lib", ".so", ".pdb",
                                                           ".mp4", ".avi", ".mov", ".mkv"))],
                  "verified": "tracked files and recursive gitlinks only, not redistribution rights"}
        (temp / "metadata").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        (temp / "checksum").write_text(f"{checksum}  {filename}\n", encoding="ascii")
        candidate.replace(root / filename)
        (temp / "metadata").replace(root / (filename + ".json"))
        (temp / "checksum").replace(root / (filename + ".sha256"))
    return root / filename, checksum


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    for name in ("fetch", "build"):
        sub = actions.add_parser(name, help="HTTPS only" if name == "fetch" else "strictly offline")
        sub.add_argument("--directory", type=Path, default=DEFAULT)
        sub.add_argument("--component", choices=tuple(PROJECTS))
    sub = actions.add_parser("verify", help="check an archive offline")
    sub.add_argument("component", choices=tuple(PROJECTS))
    sub.add_argument("archive", type=Path)
    sub.add_argument("--sha256", help="also require this archive digest")
    args = parser.parse_args()
    try:
        if args.action == "verify":
            print(args.archive, verify(args.component, args.archive, args.sha256))
        else:
            for project in ([args.component] if args.component else PROJECTS):
                if args.action == "fetch":
                    inspect(args.directory.resolve(), project, fetch=True)
                else:
                    output, sha = build(args.directory.resolve(), project)
                    print(output)
                    print(f"DESK_{project.upper()}_SOURCE_SHA256={sha}")
    except (OSError, subprocess.SubprocessError, configparser.Error, ValueError) as error:
        raise SystemExit(f"Source operation failed: {error}") from error

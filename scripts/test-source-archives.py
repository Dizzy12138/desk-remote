"""End-to-end offline source tests with synthetic Git trees, no checkout, credentials or remote."""
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
import tempfile

source = runpy.run_path(str(Path(__file__).with_name("source-archives.py")))
checks = source["CHECKS"]


def reject(callback, *args):
    try:
        callback(*args)
    except SystemExit:
        return
    raise AssertionError(f"invalid {callback.__name__} input was accepted")


def repository(root, entries):
    """Create bare fixture objects with no worktree, no Git config and no signing."""
    bare = root / "bare"
    bare.mkdir(exist_ok=True)
    stage = bare / "stage"
    env = dict(PATH=os.defpath, HOME=str(root), GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="")

    def git(*args, data=b""):
        return subprocess.run([shutil.which("git") or "git", "--git-dir", str(stage), *args],
                              input=data, env=env, check=True, stdout=subprocess.PIPE).stdout.strip().decode()

    git("init", "--quiet", "--bare", "--template=")
    rows = []
    for path, (mode, content) in entries.items():
        if mode == "160000":
            rows.append(f"160000 commit {content}\t{path}\n")
        else:
            blob = git("hash-object", "-w", "--stdin", data=content)
            rows.append(f"{mode} blob {blob}\t{path}\n")
    tree = git("mktree", "--missing", data="".join(rows).encode())
    author = "Fixture <test@example.org> 1 +0000"
    commit = git("hash-object", "-t", "commit", "-w", "--stdin",
                 data=f"tree {tree}\nauthor {author}\ncommitter {author}\n\nFixture\n".encode())
    stage.rename(bare / commit)
    return commit


with tempfile.TemporaryDirectory(prefix="desk-source-") as temp:
    root = Path(temp)
    module = b'[submodule "lib"]\npath = lib\nurl = https://github.com/example/fixture.git\n'
    leaf = {"child": ("100755", b"sample\n"), "alias": ("120000", b"child")}
    parent = {"main": ("100644", b"main\n"), ".gitmodules": ("100644", module)}
    child = repository(root, leaf)
    commit = repository(root, dict(parent, lib=("160000", child)))
    source["PROJECTS"]["Fixture"] = ("example/base", "v1", commit)
    checks["SOURCE_FILES"]["Fixture"] = {"main": hashlib.sha256(b"main\n").hexdigest(), "lib/child": None}
    files = dict(parent, **{"lib/" + key: value for key, value in leaf.items()})
    checks["SOURCE_TREES"]["Fixture"] = checks["fingerprint"]({
        name: (mode, hashlib.sha256(data).hexdigest()) for name, (mode, data) in files.items()
    })

    output, digest = source["build"](root, "Fixture")
    report = json.loads(Path(str(output) + ".json").read_bytes())
    assert [m["commit"] for m in report["sources"]] == [commit, child]
    assert report["sha256"] == digest
    assert source["verify"]("Fixture", output, digest) == digest
    assert source["build"](root, "Fixture")[1] == digest
    truncated = root / "truncated.tar.gz"
    truncated.write_bytes(output.read_bytes()[:-4])
    reject(source["verify"], "Fixture", truncated)
    reject(source["verify"], "Fixture", output, "0" * 64)
    reject(source["require_repo"], root, "https://example.invalid", commit, False)
    reject(source["require_repo"], root, "../unsafe", commit, False)
    reject(source["require_repo"], root, "example/fixture", "tip", False)

    # Changing a symlink, the mode or an unsampled submodule file must fail even if
    # the top-level samples, filename and a caller-provided archive digest match.
    for name, mode, content in (("lib/alias", "120000", b"../../outside"), ("lib/child", "100644", b"sample\n"),
                                 ("lib/child", "100755", b"alt\n"), (".git/config", "100644", b"x")):
        candidate = root / "bad.tar"
        altered = {**files, name: (mode, content)}
        with tarfile.open(candidate, "w") as archive:
            for path, (kind, data) in altered.items():
                entry = tarfile.TarInfo(path)
                if kind == "120000":
                    entry.type = tarfile.SYMTYPE
                    entry.linkname = data.decode()
                    archive.addfile(entry)
                else:
                    entry.mode = int(kind, 8) & 0o777
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
        reject(source["verify"], "Fixture", candidate, hashlib.sha256(candidate.read_bytes()).hexdigest())

    # A missing offline submodule cannot fall back to the network or replace a good artifact.
    (root / "bare" / child).rename(root / "missing")
    reject(source["build"], root, "Fixture")
    assert source["verify"]("Fixture", output) == digest

print("Offline source archive checks passed")

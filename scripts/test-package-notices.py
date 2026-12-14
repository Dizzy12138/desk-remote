"""Exercise real source checks using tiny, deterministic offline fixtures."""
from hashlib import sha256
import io
import os
from pathlib import Path
import runpy
import tarfile
from unittest.mock import patch
from zipfile import ZipFile

root = Path(__file__).resolve().parent
module = runpy.run_path(str(root / "package-notices.py"))
render = module["notices"]
required = module["SOURCE_FILES"]


def reject():
    try:
        render(True)
    except SystemExit:
        return
    raise AssertionError("incomplete release metadata accepted")


def fetch(command, check):
    url = command[-1]
    assert check and url.startswith("https://sources.example.org/")
    Path(command[-2]).write_bytes(downloads[url])


def fixture(component, change=None):
    files = {p: (component + p + "\n").encode() for p in required[component]}
    if change:
        change(files)
    data = io.BytesIO()
    if component == "Moonlight":
        with tarfile.open(fileobj=data, mode="w:gz") as tar:
            for name, content in files.items():
                entry = tarfile.TarInfo("./" + name)
                entry.size = len(content)
                tar.addfile(entry, io.BytesIO(content))
    else:
        with ZipFile(data, "w") as archive:
            for name, content in files.items():
                archive.writestr("root/" + name, content)
    return data.getvalue()


def supply(component, data):
    key = f"DESK_{component.upper()}_SOURCE"
    url = "https://sources.example.org/" + component
    os.environ[key + "_URL"] = url
    os.environ[key + "_SHA256"] = sha256(data).hexdigest()
    downloads[url] = data


downloads = {}
with patch.dict(os.environ, {}, clear=True), patch("subprocess.run", side_effect=fetch) as get:
    internal = render(False)
    assert "Internal test build" in internal
    assert "GNU GENERAL PUBLIC LICENSE" in internal and "BSD 3-Clause License" in internal
    reject()
    os.environ["DESK_SOURCE_CONTACT"] = "source@example.org"
    reject()
    os.environ["DESK_SUNSHINE_SOURCE_URL"] = "https://sources.example.org/source.zip?token=temp"
    reject()
    get.assert_not_called()
    for component, files in required.items():
        # Substitute the release digests for just these synthetic manifests. Exercise
        # actual required paths, complete-archive SHA-256, ZIP and streaming tar.
        manifest = {}
        for name, digest in files.items():
            manifest[name] = ("100644", sha256((component + name + "\n").encode()).hexdigest())
            if digest:
                assert len(bytes.fromhex(digest)) == 32
                files[name] = manifest[name][1]
        module["SOURCE_TREES"][component] = module["fingerprint"](manifest)
        supply(component, fixture(component))
    release = render(True)
    assert get.call_count == 2 and "Internal test" not in release
    assert "source@example.org" in release and release.count("SHA-256: ") == 2
    os.environ["DESK_MOONLIGHT_SOURCE_SHA256"] = "0" * 64
    reject()
    supply("Moonlight", fixture("Moonlight"))
    for bad in (b"html", fixture("Moonlight"),
                fixture("Sunshine", lambda f: f.update({"src/video.cpp": b"stale"})),
                fixture("Sunshine", lambda f: f.update({"extra": b"untracked"})),
                fixture("Sunshine", lambda f: f.update({"third-party/build-deps/package-lock.cmake": b"stale"})),
                fixture("Sunshine", lambda f: f.pop("third-party/build-deps/package-lock.cmake")),
                fixture("Sunshine", lambda f: f.update({"../x": b"unsafe"}))):
        supply("Sunshine", bad)
        reject()
    supply("Sunshine", fixture("Sunshine"))
    supply("Moonlight", fixture("Moonlight", lambda f: f.update({"app/main.cpp": b"wrong version"})))
    reject()
print("Package notice checks passed")
runpy.run_path(str(root / "test-source-archives.py"))
runpy.run_path(str(root / "test-distribution.py"))

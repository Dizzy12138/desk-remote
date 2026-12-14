"""Replace only the executable in an independently verified Sunshine lite ZIP."""
import hashlib
from pathlib import Path
import runpy
import sys
import zipfile

def stage(assets, exe, expected):
    scripts = Path(__file__).resolve().parents[1]
    verify = runpy.run_path(str(scripts / "verify-distribution.py"))
    archive = assets / "Sunshine.zip"
    payload = exe.read_bytes()
    if hashlib.sha256(payload).hexdigest() != expected.lower():
        raise SystemExit("测试版 Sunshine 程序摘要不匹配")
    verify["verify_pe"](payload, False)
    key = "Sunshine/sunshine.exe"
    temp = archive.with_suffix(".new")
    with archive.open("rb") as origin:
        if hashlib.file_digest(origin, "sha256").hexdigest() != verify["WIN_ASSETS"][archive.name]:
            raise SystemExit("原版 Sunshine 压缩包校验失败")
        origin.seek(0)
        with zipfile.ZipFile(origin) as src, zipfile.ZipFile(temp, "x") as out:
            if src.namelist().count(key) != 1:
                raise SystemExit("采集组件路径异常")
            for entry in src.infolist():
                out.writestr(entry, payload if entry.filename == key else src.read(entry))
    with zipfile.ZipFile(temp) as out:
        if out.testzip() or out.read(key) != payload:
            raise SystemExit("测试组件写入校验失败")
    temp.replace(archive)
    with (assets / "THIRD-PARTY.txt").open("a", encoding="utf-8") as notices:
        notices.write("\nInternal Windows test only. Modified Sunshine v2026.914.233613, GPL-3.0.\n"
                      "Changes: desktop gamepad startup, DXGI initialization and codec probe ordering.\n"
                      "Patch: scripts/sunshine/windows-desktop.patch\n"
                      f"Binary SHA-256: {expected.lower()}\n")

if __name__ == "__main__":
    stage(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])

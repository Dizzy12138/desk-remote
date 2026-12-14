"""Copy installer hooks with the release version and build written in.

The hooks guard against downgrades and confirm the freshly installed bundle, so
they must know exactly which build they belong to. The repository copies carry
@DESK_VERSION@ and @DESK_BUILD@ placeholders, which fail closed if a package is
ever built without this step.

Usage: stage-scripts.py SOURCE DESTINATION VERSION BUILD
"""
from pathlib import Path
import re
import shutil
import sys

PLACEHOLDERS = ("@DESK_VERSION@", "@DESK_BUILD@")


def check(version, build):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version or ""):
        raise SystemExit(f"版本号格式应为 x.y.z：{version!r}")
    if not re.fullmatch(r"[1-9][0-9]{0,8}", build or ""):
        raise SystemExit(f"构建号应为正整数：{build!r}")


def render(text, version, build):
    check(version, build)
    return text.replace("@DESK_VERSION@", version).replace("@DESK_BUILD@", build)


def stage(source, destination, version, build):
    """Copy SOURCE to a new DESTINATION directory, substituting placeholders in every file."""
    source, destination = Path(source), Path(destination)
    check(version, build)
    if destination.exists() or destination.is_symlink():
        raise SystemExit(f"目标目录已存在：{destination}")
    destination.mkdir(mode=0o755, parents=True)
    for path in sorted(source.iterdir()):
        if path.is_symlink() or not path.is_file():
            raise SystemExit(f"安装脚本目录只能包含普通文件：{path.name}")
        text = path.read_text(encoding="utf-8")
        out = destination / path.name
        out.write_text(render(text, version, build), encoding="utf-8")
        shutil.copymode(path, out)
        if any(p in out.read_text(encoding="utf-8") for p in PLACEHOLDERS):
            raise SystemExit(f"{path.name} 仍含未替换的版本占位符")
    return destination


if __name__ == "__main__":
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    stage(*sys.argv[1:])

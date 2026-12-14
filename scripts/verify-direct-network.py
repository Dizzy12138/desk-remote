"""Fail packaging on old components or a mixed/stale CLI and daemon build."""
from hashlib import sha256
from pathlib import Path
import sys

root = Path(sys.argv[1])
suffix = {"macos": "", "windows": ".exe"}[sys.argv[2]]
names = ["tailscale" + suffix, "tailscaled" + suffix]
manifest = root / "direct-only.sha256"
if not manifest.is_file():
    sys.exit("缺少直连组件校验文件，请重新运行 scripts/build-desktop-network.sh")
lines = manifest.read_text().splitlines()
if len(lines) != len(names):
    sys.exit("直连组件清单不完整")
for name, expected in zip(names, lines):
    data = (root / name).read_bytes()
    if expected.split() != [sha256(data).hexdigest(), name] or b"-deskremote-direct-only" not in data:
        sys.exit(f"{name} 并非本次直连组件，拒绝打包")

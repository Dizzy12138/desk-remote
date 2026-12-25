"""Run on both Macs with a private one-run key and an existing loopback signaling tunnel."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import compare


def plan(air, duration, desktop):
    for source_air in [True, False]:
        source = source_air == air
        for seconds in [12, duration]:
            yield (("host" if desktop else "window") if source else "view"), seconds


def main():
    parser = argparse.ArgumentParser(description="Desk RTC 双向验收。默认只采集测试动画。")
    parser.add_argument("side", choices=["air", "pro"])
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--desktop", action="store_true")
    parser.add_argument("--seconds", type=int, default=900)
    parser.add_argument("--quality", choices=["auto", "720p", "1080p", "4k"], default="1080p")
    args = parser.parse_args()
    if not 10 <= args.seconds <= 3600 or not args.binary.is_file():
        parser.error("检查测试时长和 DeskRTC 路径")
    if args.desktop:
        if input("两轮将共享真实桌面。仅确认双方身份和环境后输入 SHARE 继续：") != "SHARE":
            return 1
    folder = Path(tempfile.mkdtemp(prefix="Desk-Duplex-"))
    print("日志", folder, flush=True)
    env = os.environ.copy()
    env["DESK_QUALITY"] = str(["auto", "720p", "1080p", "4k"].index(args.quality))
    air = args.side == "air"
    for index, (role, seconds) in enumerate(plan(air,args.seconds,args.desktop)):
        path = folder / f"{index+1}-{role}.log"
        print(index+1, role, seconds, flush=True)
        cmd = [sys.executable, str(Path(__file__).with_name("pair.py")), role,
               "--binary", str(args.binary), "--key", str(args.key), "--seconds", str(seconds)]
        if air:
            cmd.append("--listen")
        with path.open("w") as log:
            result = subprocess.run(cmd, stdout=log,stderr=subprocess.STDOUT,env=env)
        if result.returncode:
            print("本轮失败，请检查",path)
            return 1
        if role == "view":
            print("信令至出画毫秒、引擎毫秒、有效时长、实显 FPS、每秒达 55 帧比例、最大间隔毫秒",
                  compare.summary(path), "解码尺寸采样", compare.resolutions(path),flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

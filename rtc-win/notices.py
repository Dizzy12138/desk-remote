"""Print the licenses of every library compiled into DeskRTC.exe. Fails when one is missing or not permissive."""
import json
from pathlib import Path
import re
import subprocess
import sys

ALLOWED = {"MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "ISC", "Zlib", "Unicode-3.0", "0BSD", "Unlicense", "CC0-1.0",
           "Apache-2.0 WITH LLVM-exception", "MIT-0"}

meta = json.loads(subprocess.run(
    ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", sys.argv[1]],
    check=True, stdout=subprocess.PIPE).stdout)
packages = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
root = meta["resolve"]["root"]
seen, queue = set(), [root]
while queue:
    current = queue.pop()
    if current in seen:
        continue
    seen.add(current)
    # Only what ends up in the program: not build scripts or test helpers.
    queue += [d["pkg"] for d in nodes[current]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
seen.remove(root)

texts = {}
print("DeskRTC.exe is built from these Rust libraries, and the Rust standard library (MIT OR Apache-2.0).\n")
for package in sorted((packages[i] for i in seen), key=lambda p: (p["name"], p["version"])):
    expression = (package["license"] or "").replace("/", " OR ")
    # Every AND part needs one permitted alternative.
    for part in re.split(r"\s+AND\s+", expression.replace("(", "").replace(")", "")):
        if not any(option.strip() in ALLOWED for option in part.split(" OR ")):
            raise SystemExit(f"{package['name']}: license {expression!r} is not permitted")
    print(f"- {package['name']} {package['version']} ({expression}) {package['repository'] or ''}")
    folder = Path(package["manifest_path"]).parent
    for file in sorted(folder.iterdir()):
        if file.is_file() and re.match(r"(?i)(licen[sc]e|copying|notice|unlicense)", file.name):
            text = file.read_text(encoding="utf-8", errors="replace").strip()
            texts.setdefault(text, []).append(package["name"])
for text, names in texts.items():
    print("\n" + "-" * 79 + "\n" + ", ".join(names) + "\n" + "-" * 79 + "\n" + text)

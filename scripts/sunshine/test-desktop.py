"""Verify the pinned Windows startup hunk with stub driver discovery on any C++17 host."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

patch = Path(__file__).with_name("windows-desktop.patch").resolve()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "src").mkdir()
    source = root / "src/main.cpp"
    shutil.copyfile(Path(sys.argv[1]) / "src/main.cpp", source)
    shutil.copyfile(Path(sys.argv[1]) / "src/video.cpp", root / "src/video.cpp")
    subprocess.run(["patch", "-p1", "-i", str(patch)], cwd=root, check=True)
    tests = (root / "src/video.cpp").read_text().split("auto test_yuv444 =", 1)[1].split("test_yuv444(encoder.h264", 1)[0]
    blocks = tests.split("const config_t config =")[1:]
    assert len(blocks) == 3
    for block in blocks:
        assert block.index("if (!flag_map[encoder_t::PASSED])") < block.index("reset_display(") < block.index("if (!disp)")
    text = source.read_text()
    start = text.index("  if (config::input.controller) {")
    body = text[start:text.index("#endif", start)]
    test = r"""
#include <cassert>
int calls = 0, selections = 0;
bool authorized = false, forwarded = false;
namespace config {
    struct Input { bool controller; } input;
    void select_all_gamepad_drivers_if_licensed(bool ok) { ++selections; forwarded = ok; }
}
namespace lvh {
    struct Result { struct License { bool licensed() { return authorized; } } license; };
    Result get_license_status() { ++calls; return {}; }
}
void initialize() {
""" + body + r"""
}
int main() {
    config::input.controller = false;
    initialize();
    assert(calls == 0 && selections == 0);
    config::input.controller = true;
    initialize();
    assert(calls == 1 && selections == 1 && !forwarded);
    authorized = true;
    initialize();
    assert(calls == 2 && selections == 2 && forwarded);
}
"""
    exe = root / "desktop"
    subprocess.run(["c++", "-std=c++17", "-x", "c++", "-", "-o", str(exe)], input=test, text=True, check=True)
    subprocess.run([str(exe)], check=True)
print("Windows controller startup branch passed")

# Run the exact pre-probe guard together with the upstream cache predicate.
video = (Path(sys.argv[1]) / "src/video.cpp").read_text()
condition = next(line.strip() for line in video.splitlines() if "if (chosen_encoder &&" in line)
start = text.index("  DWORD desk_session =")
prime = text[start:text.index("#endif", start)]
assert text.index("if (video::probe_encoders())", start) > start
test = r"""
#include <cassert>
using DWORD = unsigned long;
namespace config { struct Input { bool controller; } input; }
constexpr int SM_REMOTESESSION = 1, SM_CMONITORS = 2, ALWAYS_REPROBE = 1;
int uptime = 120000, remote = 0, monitors = 1, probes = 0;
DWORD session = 1, console = 1;
bool current = false, dxgi = true, session_known = true;
int GetTickCount64() { return uptime; }
int GetSystemMetrics(int k) { return k == SM_REMOTESESSION ? remote : monitors; }
DWORD GetCurrentProcessId() { return 42; }
bool ProcessIdToSessionId(DWORD, DWORD *out) { *out = session; return session_known; }
DWORD WTSGetActiveConsoleSessionId() { return console; }
namespace platf {
    bool needs_encoder_reenumeration() {
        if (current) return false;
        current = dxgi;
        return true;
    }
}
struct Encoder { int flags; } hw{0}, sw{ALWAYS_REPROBE};
Encoder *chosen_encoder;
int probe(Encoder *result) {
""" + condition + r"""
        return 0;
    }
    ++probes;
    chosen_encoder = result;
    return result ? 0 : -1;
}
void check(int expected, Encoder *initial = &hw, bool changed = false) {
    current = false;
    chosen_encoder = nullptr;
    probes = 0;
""" + prime + r"""
    probe(initial);
    if (changed) current = false;
    probe(&hw);
    assert(probes == expected);
}
int main() {
    check(1);
    check(2, nullptr);
    check(2, &sw);
    check(2, &hw, true);
    dxgi = false; check(2); dxgi = true;
    session_known = false; check(2); session_known = true;
    console = 2; check(2); console = 1;
    session = 0; check(2); session = 1;
    monitors = 2; check(2); monitors = 1;
    remote = 1; check(2); remote = 0;
    uptime = 119999; check(2); uptime = 120000;
    config::input.controller = true; check(2);
}
"""
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / "probe"
    subprocess.run(["c++", "-std=c++17", "-x", "c++", "-", "-o", str(exe)], input=test, text=True, check=True)
    subprocess.run([str(exe)], check=True)
print("Windows DXGI baseline and invalidation branches passed")

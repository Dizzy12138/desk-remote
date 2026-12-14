"""Exercise the actual patched encoder bookkeeping without capturing a desktop."""
from pathlib import Path
import subprocess, sys, tempfile

source = (Path(sys.argv[1]) / "src/video.cpp").read_text()
send = source.index("    if (frame->flags & AV_FRAME_FLAG_KEY)", source.index("  int encode_avcodec("))
receive = source.index("      auto &pending = session.pending_idrs;", send)
record = source[send:source.index("    while (ret >= 0)", send)]
check = source[receive:source.index("      if (session.inject)", receive)]
program = r"""
#include <set>
#include <cassert>
#include <cstdint>
#include <sstream>
#include <string_view>
using namespace std::literals;
constexpr int AV_FRAME_FLAG_KEY=2, AV_PKT_FLAG_KEY=1;
constexpr int64_t AV_NOPTS_VALUE=INT64_MIN;
struct { std::set<int64_t> pending_idrs; } session;
int error=0,debug=0,warning=0;
#define BOOST_LOG(level) (++level, std::ostringstream())
void submit(int64_t frame_nr, bool key) {
    struct Frame {int flags;} input{key?AV_FRAME_FLAG_KEY:0}, *frame=&input;
""" + record + r"""
}
void packet(int64_t pts, bool key) {
    struct Packet {int64_t pts; int flags;} output{pts,key?AV_PKT_FLAG_KEY:0}, *av_packet=&output;
""" + check + r"""
}
int main(){
    submit(11,true); packet(10,false); assert(!error && !debug);
    submit(12,true); packet(11,true); packet(12,true); assert(!error && debug==2);
    submit(13,true); packet(13,false); assert(error==1);
    submit(14,true); packet(15,true); assert(error==2);
    submit(16,true); packet(AV_NOPTS_VALUE,false); assert(warning==1 && error==2);
    packet(16,true); assert(debug==3 && session.pending_idrs.empty());
    for(int i=17;i<82;++i) submit(i,true);
    assert(session.pending_idrs.size()==64 && error==3);
}
"""
with tempfile.TemporaryDirectory() as directory:
    exe = Path(directory) / 'test-idr'
    subprocess.run(['c++','-std=c++17','-x','c++','-','-o',str(exe)],input=program,text=True,check=True)
    subprocess.run([str(exe)],check=True)
print("IDR matching passed")

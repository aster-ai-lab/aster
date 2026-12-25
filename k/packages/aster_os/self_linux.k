namespace product;
import std;

fn executable(out: u8[>..]&) -> bool {
    out.append("/proc/self/exe");
    return true;
}

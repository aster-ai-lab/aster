namespace product;
import std;
import os;

fn executable(out: u8[>..]&) -> bool {
    out.append("/proc/self/exe");
    return true;
}

fn arguments(out: u8[][>..]&) -> bool {
    for value in args() { out.push(value); }
    return true;
}

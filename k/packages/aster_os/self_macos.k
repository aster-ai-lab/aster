// Use the kernel/dyld path rather than argv[0] or the caller's PATH.
namespace product;
import std;
import os;

extern fn image_path(start: u8&, limit: u32&) -> i32 = "_NSGetExecutablePath";

fn executable(out: u8[>..]&) -> bool {
    var path: u8[4096] = [0; 4096];
    var size: u32 = 4096;
    if image_path(path[0], size) != 0 { return false; }
    let n = find(path[..], "\0");
    return n > 0 && realpath(path[..n], out) && out.len > 0 && out[0] == '/';
}

fn arguments(out: u8[][>..]&) -> bool {
    for value in args() { out.push(value); }
    return true;
}

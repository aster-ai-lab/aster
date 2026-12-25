namespace product;
import std;

extern "kernel32" {
    fn GetModuleFileNameW(module: u64, path: u16&, count: u32) -> u32;
    fn WideCharToMultiByte(page: u32, flags: u32, src: const u16&, n: i32, dst: u8&, size: i32, fallback: u64, used: u64) -> i32;
}

fn executable(out: u8[>..]&) -> bool {
    var path: u16[>..] = [];
    path.resize(32768, 0);
    let n = GetModuleFileNameW(0, path[0], 32768);
    if n == 0 || n >= 32768 { return false; }
    var bytes: u8[>..] = [];
    bytes.resize(131072, 0);
    let count = WideCharToMultiByte(65001, 0x80, path[0], n as! i32, bytes[0], 131072, 0, 0);
    if count <= 0 { return false; }
    out.append(bytes[..count as i64]);
    return true;
}

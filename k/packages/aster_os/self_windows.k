namespace product;
import std;
import binary;
import ffi;
import .duplex_windows;
import .volumes_windows;

extern "kernel32" {
    fn GetCommandLineW() -> u64;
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

// The runtime's narrow argv has already lost characters outside the ANSI code page.
fn arguments(out: u8[][>..]&) -> bool {
    var count: i32 = 0;
    let argv = volume::CommandLineToArgvW(GetCommandLineW(), count);
    if argv == 0 { return false; }
    defer volume::LocalFree(argv);
    if count <= 0 || count > 32768 { return false; }
    let pointers = ffi::bytes(argv, count * 8);
    if pointers.len != count * 8 { return false; }
    for i in count {
        let p = binary::u64le(pointers, i * 8);
        if p == 0 { return false; }
        let units = volume::lstrlenW(p);
        if units < 0 || units >= 32768 { return false; }
        var bytes = ffi::bytes(p, units * 2);
        defer secure_zero(bytes[..]);
        var value: u8[>..] = [];
        if bytes.len != units * 2 || !duplex::decode_path(bytes, value) { return false; }
        out.push(value[..]);
    }
    return true;
}

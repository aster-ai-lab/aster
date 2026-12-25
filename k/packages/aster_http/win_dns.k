// Windows x64 and ARM64 ADDRINFOW. Return numeric addresses only.
// The request handle receives the approved IP separately from the TLS name.
namespace agent_http;
import std;
import ffi;
import http.client;
import aster_os;

extern "ws2_32" {
    fn WSAStartup(version: u16, data: u8&) -> i32;
    fn WSACleanup() -> i32;
    fn GetAddrInfoW(host: u64, service: u64, hints: u64, result: u64&) -> i32;
    fn FreeAddrInfoW(addresses: u64);
    fn inet_ntop(family: i32, source: u64, out: u8&, capacity: u64) -> u64;
}

fn resolve(host: const u8[:], raw: u8[>..]&) -> bool {
    if host.len == 0 || host.len > 255 || contains(host, 0) || contains(host, '%') { return false; }
    var startup: u8[512] = [0; 512];
    if WSAStartup(0x0202, startup[0]) != 0 { return false; }
    defer WSACleanup();
    let name = duplex::wide(host);
    let hints = ffi::alloc(48);
    if hints == 0 { return false; }
    defer ffi::free(hints);
    let empty: u8[48] = [0; 48];
    if !ffi::write_bytes(hints, empty[..]) { return false; }
    ffi::store_u32(hints + 8, 1);
    ffi::store_u32(hints + 12, 6);
    var first: u64 = 0;
    if GetAddrInfoW(ffi::slice_ptr(name), 0, hints, first) != 0 || first == 0 { return false; }
    defer FreeAddrInfoW(first);
    var addr = first;
    for _ in 128 {
        if addr == 0 { break; }
        let family = ffi::load_i32(addr + 4);
        let size = ffi::load_u64(addr + 16);
        let socket = ffi::load_u64(addr + 32);
        if socket == 0 || !((family == 2 && size >= 16) || (family == 23 && size >= 28)) { return false; }
        let ip = if family == 2 { socket + 4 } else { socket + 8 };
        var buffer: u8[64] = [0; 64];
        if inet_ntop(family, ip, buffer[0], 64) == 0 { return false; }
        let end = find(buffer[..], "\0");
        if end < 1 { return false; }
        raw.append(buffer[..end]);
        raw.push('\n');
        addr = ffi::load_u64(addr + 40);
    }
    return raw.len > 0 && addr == 0;
}

fn approved(host: const u8[:], private: bool, selected: u8[>..]&) -> bool {
    var all: u8[>..] = [];
    if !resolve(host, all) { return false; }
    for ip in split(all[..], '\n') {
        if ip.len == 0 { continue; }
        if !http::is_ip_allowed(ip, private) { return false; }
        if selected.len == 0 { selected.append(ip); }
    }
    return selected.len > 0;
}

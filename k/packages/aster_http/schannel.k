// x64 / ARM64 SSPI. The system verifies the server chain and host name.
// No client identities, implicit credentials, or private trust stores.
namespace agent_http;
import std;
import ffi;
import sync;
import time;
import aster_os;

extern "secur32" {
    fn AcquireCredentialsHandleW(principal: u64, name: u64, use: u32, logon: u64, auth: u64, callback: u64, user: u64, cred: u64, expires: u64) -> u32;
    fn FreeCredentialsHandle(cred: u64) -> u32;
    fn InitializeSecurityContextW(cred: u64, prior: u64, host: u64, flags: u32, reserved: u32, encoding: u32, input: u64,
        reserved2: u32, context: u64, output: u64, attributes: u32&, expires: u64) -> u32;
    fn DeleteSecurityContext(context: u64) -> u32;
    fn QueryContextAttributesW(context: u64, attribute: u32, output: u64) -> u32;
    fn FreeContextBuffer(buffer: u64) -> u32;
    fn EncryptMessage(context: u64, qop: u32, data: u64, seq: u32) -> u32;
    fn DecryptMessage(context: u64, data: u64, seq: u32, qop: u64) -> u32;
}

extern "crypt32" {
    fn CertFreeCertificateContext(cert: u64) -> i32;
    fn CertGetCertificateChain(engine: u64, cert: u64, instant: u64, store: u64, params: u64,
        flags: u32, reserved: u64, output: u64) -> i32;
    fn CertFreeCertificateChain(chain: u64);
    fn CertVerifyCertificateChainPolicy(policy: u64, chain: u64, params: u64, status: u64) -> i32;
}

const INCOMPLETE: u32 = 0x80090318;
const CONTINUE: u32 = 0x00090312;
const EXPIRED: u32 = 0x00090317;
const RENEGOTIATE: u32 = 0x00090321;
const DATA: u32 = 1;
const TOKEN: u32 = 2;
const EXTRA: u32 = 5;
const TRAILER: u32 = 6;
const HEADER: u32 = 7;

struct Secure {
    storage: u64 = 0,
    cred: u64 = 0,
    context: u64 = 0,
    valid: bool = false,
    header: i64 = 0,
    trailer: i64 = 0,
    maximum: i64 = 0,
    host: u8[..256] = "",
}

fn secure_close(s: Secure&) {
    if s.context != 0 { DeleteSecurityContext(s.context); }
    if s.cred != 0 { FreeCredentialsHandle(s.cred); }
    if s.storage != 0 { ffi::free(s.storage); }
    s = Secure { .. };
}

fn secure_open(s: Secure&, host: const u8[:]) -> bool {
    if host.len == 0 || host.len > s.host.cap || contains(host, 0) { return false; }
    s.host.append(host);
    // Handles (2 x 16), SCH_CREDENTIALS (72), TLS_PARAMETERS (40),
    // two SecBufferDesc + 4 x SecBuffer (2 x 80), stream sizes (20).
    s.storage = ffi::alloc(328);
    if s.storage == 0 { return false; }
    let zeros: u8[328] = [0; 328];
    if !ffi::write_bytes(s.storage, zeros[..]) { return false; }
    let options = s.storage + 32;
    let protocols = options + 72;
    ffi::store_u32(options, 5);
    // Strong crypto, automatic validation, chain revocation except root,
    // no automatic selection of a default client certificate.
    ffi::store_u32(options + 52, 0x00400430);
    ffi::store_u32(options + 56, 1);
    ffi::store_u64(options + 64, protocols);
    ffi::store_u32(protocols + 16, 0x2a8); // disable SSL 2/3, TLS 1.0/1.1
    let package = duplex::wide("Microsoft Unified Security Protocol Provider");
    if AcquireCredentialsHandleW(0, ffi::slice_ptr(package), 2, 0, options, 0, 0, s.storage, 0) != 0 { return false; }
    s.cred = s.storage;
    return true;
}

fn buffers(addr: u64, count: u32) {
    ffi::store_u32(addr, 0);
    ffi::store_u32(addr+4, count);
    ffi::store_u64(addr+8, addr+16);
    for i in (count as i64) {
        let item = addr + 16 + (i as u64)*16;
        ffi::store_u64(item, 0);
        ffi::store_u64(item+8, 0);
    }
}

fn buffer(item: u64, kind: u32, ptr: u64, count: i64) {
    ffi::store_u32(item, count as u32);
    ffi::store_u32(item+4, kind);
    ffi::store_u64(item+8, ptr);
}

fn keep_tail(incoming: u8[>..]&, count: i64) -> bool {
    if count < 0 || count > incoming.len { return false; }
    let tail = str(incoming[incoming.len - count..]);
    incoming.clear();
    incoming.append(tail[..]);
    return true;
}

// Some implementations can complete the handshake even when automatic
// validation was requested and the peer is untrusted. Ask the platform
// for an explicit verdict before allowing any application data.
fn verify_peer(s: const Secure&, hostname: u64) -> bool {
    let memory = ffi::alloc(120);
    if memory == 0 { return false; }
    defer ffi::free(memory);
    let zero: u8[120] = [0; 120];
    if !ffi::write_bytes(memory, zero[..]) || QueryContextAttributesW(s.context, 0x53, memory) != 0 { return false; }
    let cert = ffi::load_u64(memory);
    if cert == 0 { return false; }
    defer CertFreeCertificateContext(cert);
    let options = memory + 16; // CERT_CHAIN_PARA without optional extension fields
    let oid = memory + 48;
    let server_auth = "1.3.6.1.5.5.7.3.1\0";
    ffi::store_u32(options, 32);
    ffi::store_u32(options + 16, 1);
    ffi::store_u64(options + 24, oid);
    ffi::store_u64(oid, ffi::slice_ptr(server_auth));
    let store = ffi::load_u64(cert + 32);
    // Require chain revocation checking except for the trust anchor.
    if CertGetCertificateChain(0, cert, 0, store, options, 0x40000000, 0, memory + 8) == 0 { return false; }
    let chain = ffi::load_u64(memory + 8);
    if chain == 0 { return false; }
    defer CertFreeCertificateChain(chain);
    let policy = memory + 56;
    let tls = memory + 72;
    let status = memory + 96;
    ffi::store_u32(policy, 16);
    ffi::store_u64(policy + 8, tls);
    ffi::store_u32(tls, 24);
    ffi::store_u32(tls + 4, 2); // AUTHTYPE_SERVER, no ignore flags
    ffi::store_u64(tls + 16, hostname);
    ffi::store_u32(status, 24);
    ffi::store_u32(status + 4, 0xffffffff);
    return CertVerifyCertificateChainPolicy(4, chain, policy, status) != 0 &&
        ffi::load_u32(status + 4) == 0 && ffi::load_u32(chain + 4) == 0;
}

fn handshake(s: Secure&, sock: i64, incoming: u8[>..]&, token: sync::CancelToken, until: i64) -> bool {
    let name = duplex::wide(s.host);
    let input = s.storage+144;
    let output = input+80;
    var need = false;
    for _ in 256 {
        if sync::cancel_token_is_canceled(token) || time::monotonic_ns() >= until { return false; }
        var descriptor: u64 = 0;
        if s.context != 0 {
            if need || incoming.len == 0 {
                if tcp_read(sock, incoming, token, until) <= 0 || incoming.len > 1048576 { return false; }
            }
            buffers(input, 2);
            buffer(input+16, TOKEN, ffi::slice_ptr(incoming), incoming.len);
            descriptor = input;
        }
        buffers(output, 1);
        buffer(output+16, TOKEN, 0, 0);
        var attributes: u32 = 0;
        // Stream, allocate output, use supplied credentials only, require
        // confidentiality, replay detection and sequence detection.
        let status = InitializeSecurityContextW(s.cred, s.context, ffi::slice_ptr(name), 0x819c, 0, 16,
            descriptor, 0, s.storage + 16, output, attributes, 0);
        if status == 0 || status == CONTINUE { s.context = s.storage + 16; }
        let bytes = ffi::load_u32(output+16) as i64;
        let payload = ffi::load_u64(output+24);
        if payload != 0 {
            var ok = bytes <= 1048576;
            if ok && bytes > 0 { ok = tcp_send(sock, ffi::bytes(payload, bytes), token, until); }
            FreeContextBuffer(payload);
            if !ok { return false; }
        } else if bytes != 0 { return false; }
        need = status == INCOMPLETE;
        if need && s.context != 0 { continue; }
        if status != 0 && status != CONTINUE { return false; }
        if descriptor != 0 {
            let extra = if ffi::load_u32(input+36) == EXTRA { ffi::load_u32(input+32) as i64 } else { 0 };
            if !keep_tail(incoming, extra) { return false; }
        }
        if status == CONTINUE { continue; }
        if (attributes & 0x8010) != 0x8010 || !verify_peer(s, ffi::slice_ptr(name)) { return false; }
        let sizes = s.storage+304;
        if QueryContextAttributesW(s.context, 4, sizes) != 0 { return false; }
        s.header = ffi::load_u32(sizes);
        s.trailer = ffi::load_u32(sizes+4);
        s.maximum = ffi::load_u32(sizes+8);
        s.valid = s.maximum > 0 && s.maximum <= 65536 && s.header + s.trailer <= 16384;
        return s.valid;
    }
    return false;
}

fn secure_send(s: const Secure&, sock: i64, data: const u8[:], token: sync::CancelToken, until: i64) -> bool {
    let input = s.storage+144;
    buffers(input, 4);
    var raw: u8[>..] = [];
    raw.resize(s.header+s.trailer+data.len, 0);
    let start = ffi::slice_ptr(raw);
    let body = start + (s.header as u64);
    if !ffi::write_bytes(body, data) { return false; }
    buffer(input+16, HEADER, start, s.header);
    buffer(input+32, DATA, body, data.len);
    buffer(input+48, TRAILER, body+(data.len as u64), s.trailer);
    if EncryptMessage(s.context, 0, input, 0) != 0 { return false; }
    var wire: u8[>..] = [];
    for i in 3 {
        let entry = input + 16 + (i as u64)*16;
        let size = ffi::load_u32(entry) as i64;
        if size > raw.len || (size > 0 && !ffi::bytes(ffi::load_u64(entry+8), size, wire)) { return false; }
    }
    return tcp_send(sock, wire, token, until);
}

fn secure_read(s: Secure&, sock: i64, incoming: u8[>..]&, out: u8[>..]&, token: sync::CancelToken, until: i64) -> i64 {
    let input = s.storage+144;
    let original = out.len;
    var need = false;
    while time::monotonic_ns() < until {
        if sync::cancel_token_is_canceled(token) { return -1; }
        if need || incoming.len == 0 {
            let received = tcp_read(sock, incoming, token, until);
            if received <= 0 { return if received == 0 { -2 } else { received }; }
            if incoming.len > 1048576 { return -2; }
        }
        buffers(input, 4);
        buffer(input+16, DATA, ffi::slice_ptr(incoming), incoming.len);
        let status = DecryptMessage(s.context, input, 0, 0);
        if status == EXPIRED { return 0; }
        need = status == INCOMPLETE;
        if need { continue; }
        if status != 0 && status != RENEGOTIATE { return -2; }
        var extra = 0;
        for i in 4 {
            let entry = input + 16 + (i as u64)*16;
            let size = ffi::load_u32(entry) as i64;
            let kind = ffi::load_u32(entry+4);
            if size > incoming.len { return -2; }
            if kind == EXTRA { extra = size; }
            if kind == DATA && size > 0 && !ffi::bytes(ffi::load_u64(entry+8), size, out) { return -2; }
        }
        if extra >= incoming.len || !keep_tail(incoming, extra) { return -2; }
        if status == RENEGOTIATE && !handshake(s, sock, incoming, token, until) { return -2; }
        if out.len > original { return out.len - original; }
    }
    return -3;
}

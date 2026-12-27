// Node publishes binary OpenPGP detached signatures over SHASUMS256.txt.
// Parse the v4 packet framing here. Only keys embedded at build time can
// reach the standard library signature verifiers.
namespace nodesig;
import std;
import binary;
import base64;
import crypto;
import crypto.otp;
import crypto.rsa;
import crypto.ed25519;

const KEYS = embed_file("../../../crates/use/tool-acquire/src/http/node/node.asc");
const LIMIT = 1048576;
const SIGNATURE_LIMIT = 65536;

struct Packet {
    tag: i64 = -1,
    first: i64 = 0,
    end: i64 = 0,
}

fn packet(raw: const u8[:], start: i64) -> Packet {
    let bad = Packet { .. };
    if start < 0 || start + 2 > raw.len || raw[start] < 128 { return bad; }
    let byte = raw[start];
    var tag = (byte & 63) as i64;
    var pos = start + 1;
    var length = 0;
    if (byte & 64) != 0 {
        let first = raw[pos] as i64;
        pos++;
        if first < 192 { length = first; }
        else if first < 224 && pos < raw.len {
            length = (first - 192) * 256 + raw[pos] + 192;
            pos++;
        } else if first == 255 {
            let size, ok = binary::read_u32be(raw, pos);
            if !ok { return bad; }
            length = size;
            pos += 4;
        } else { return bad; }
    } else {
        tag = (byte >> 2) & 15;
        let kind = byte & 3;
        if kind == 3 { return bad; }
        let width = if kind == 0 { 1 } else if kind == 1 { 2 } else { 4 };
        if width > raw.len - pos { return bad; }
        for _ in width { length = length * 256 + raw[pos]; pos++; }
    }
    if length > raw.len - pos { return bad; }
    return Packet { tag: tag, first: pos, end: pos + length };
}

fn integer(raw: const u8[:], pos: i64) -> const u8[:] {
    let bits, ok = binary::read_u16be(raw, pos);
    if !ok || bits == 0 { return ""; }
    let bytes = ((bits as i64) + 7) / 8;
    if bytes > raw.len - pos - 2 { return ""; }
    return raw[pos+2..pos+2+bytes];
}

fn matches(key: const u8[:], issuer: const u8[:]) -> bool {
    if key.len > 65535 { return false; }
    var framed: u8[>..] = [];
    framed.push(0x99);
    binary::write_u16be(framed, key.len as u16);
    framed.append(key);
    // SHA-1 is only the identifier format of a v4 key. The signed data
    // always uses SHA-256.
    let identity = otp::sha1_raw(framed);
    return identity[..] == issuer;
}

fn check(key: const u8[:], message: const u8[:], signature: const u8[:], algorithm: u8) -> bool {
    if key.len < 8 || key[0] != 4 || key[5] != algorithm { return false; }
    let first = integer(signature, 0);
    if first.len == 0 { return false; }
    if algorithm == 1 {
        let n = integer(key, 6);
        let e = integer(key, 8 + n.len);
        if n.len < 256 || n.len > 512 || e.len == 0 || 10 + n.len + e.len != key.len ||
           first.len > n.len || first.len + 2 != signature.len { return false; }
        var padded: u8[>..] = [];
        for _ in n.len - first.len { padded.push(0); }
        padded.append(first);
        return rsa::verify_pkcs1_v15_sha256(n, e, message, padded);
    }
    if algorithm != 22 || key.len != 51 || key[6..16] != "\x09\x2b\x06\x01\x04\x01\xda\x47\x0f\x01" ||
       key[16..19] != "\x01\x07\x40" { return false; }
    let second = integer(signature, 2 + first.len);
    if first.len > 32 || second.len == 0 || second.len > 32 || 4 + first.len + second.len != signature.len { return false; }
    var bytes: u8[64] = [0; 64];
    for byte, i in first { bytes[32-first.len+i] = byte; }
    for byte, i in second { bytes[64-second.len+i] = byte; }
    let digest = crypto::sha256(message);
    return ed25519::verify(key[19..], digest[..], bytes[..]);
}

fn trusted(issuer: const u8[:], message: const u8[:], signature: const u8[:], algorithm: u8) -> bool {
    var body: u8[>..] = [];
    var active = false;
    for raw in split(KEYS, '\n') {
        let line = trim(raw);
        if line == "-----BEGIN PGP PUBLIC KEY BLOCK-----" {
            active = true;
            body.clear();
        } else if active && line == "-----END PGP PUBLIC KEY BLOCK-----" {
            active = false;
            var keys: u8[>..] = [];
            if !base64::decode_strict(keys, body) { return false; }
            var at = 0;
            while at < keys.len {
                let entry = packet(keys, at);
                if entry.tag < 0 { return false; }
                at = entry.end;
                if entry.tag != 6 && entry.tag != 14 { continue; }
                let key = keys[entry.first..entry.end];
                if matches(key, issuer) && check(key, message, signature, algorithm) { return true; }
            }
        } else if active && line.len > 0 && line[0] != '=' && !contains(line, ':') { body.append(line); }
    }
    return false;
}

fn verify(data: const u8[:], raw: const u8[:]) -> bool {
    if data.len == 0 || data.len > LIMIT || raw.len > SIGNATURE_LIMIT { return false; }
    let entry = packet(raw, 0);
    if entry.tag != 2 || entry.end != raw.len { return false; }
    let sig = raw[entry.first..entry.end];
    if sig.len < 12 || sig[0] != 4 || sig[1] != 0 || (sig[2] != 1 && sig[2] != 22) || sig[3] != 8 { return false; }
    let hashed, ok = binary::read_u16be(sig, 4);
    let end = 6 + (hashed as i64);
    let extra, valid = binary::read_u16be(sig, end);
    let start = end + 2 + extra;
    if !ok || !valid || start + 2 > sig.len { return false; }
    var pos = 6;
    var issuer = -1;
    while pos < end {
        let size = sig[pos] as i64;
        if size < 1 || size >= 192 || pos + 1 + size > end { return false; }
        let kind = sig[pos+1];
        if kind == 33 {
            if issuer >= 0 || size != 22 || sig[pos+2] != 4 { return false; }
            issuer = pos + 3;
        } else if (kind & 128) != 0 { return false; }
        pos += size + 1;
    }
    if issuer < 0 { return false; }
    var message: u8[>..] = [];
    message.append(data);
    message.append(sig[..end]);
    message.append("\x04\xff");
    binary::write_u32be(message, end as u32);
    let digest = crypto::sha256(message);
    if digest[..2] != sig[start..start+2] { return false; }
    return trusted(sig[issuer..issuer+20], message, sig[start+2..], sig[2]);
}

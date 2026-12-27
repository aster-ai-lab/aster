// Preserve Node's complete distribution. npm and npx are relative symlinks
// on POSIX and command files on Windows.
namespace nodearchive;
import std;
import path;
import archive.tar;
import compress.gzip;
import aster_office.container;
import .tool_payload;
import .tool_integrity;
import .update_command;

fn stem(version: const u8[:], host: const u8[:], arch: const u8[:], identity: const u8[:]) -> u8[>..] {
    if host != "darwin" && host != "windows" && (host != "linux" || ends_with(identity, "-musl")) { return str(""); }
    let cpu = if arch == "amd64" || arch == "x86_64" { "x64" } else if arch == "arm64" || arch == "aarch64" { "arm64" } else { "" };
    if cpu.len == 0 { return str(""); }
    return str("node-v", version, "-", if host == "windows" { "win" } else { host }, "-", cpu);
}

fn checksum(data: const u8[:], name: const u8[:], out: u8[>..]&) -> bool {
    for line in split(data, '\n') {
        let hash, rest, found = split_once(trim(line), ' ');
        if !found || trim(rest) != name { continue; }
        if out.len != 0 || !pairupdate::hex_digest(hash) { return false; }
        out.append(hash);
    }
    to_lower(out[..]);
    return out.len == 64;
}

fn append(files: toolpayload::Files&, base: const u8[:], path: const u8[:], data: const u8[:],
          executable: bool, kind: toolpayload::Kind) -> bool {
    let prefix, raw, nested = split_once(path, '/');
    if prefix != base { return false; }
    if !nested || raw.len == 0 { return kind == .Directory; }
    let key = if kind == .Directory && ends_with(raw, "/") { raw[..raw.len-1] } else { raw };
    if kind == .Link {
        if data.len == 0 || data.len > 4096 || contains(data, 0) || contains(data, '\\') || contains(data, ':') ||
           path::is_abs(data) { return false; }
        var target: u8[>..] = [];
        path::join(path::dir(key), data, target);
        if !toolcheck::member(target) { return false; }
    }
    return toolpayload::add(files, key, data, executable, kind);
}

fn tarball(files: toolpayload::Files&, base: const u8[:], raw: const u8[:]) -> bool {
    var data: u8[>..] = [];
    var arc = tar::Archive { .. };
    if gzip::decompress(raw, toolpayload::EXPANDED, data) <= 0 || !tar::parse(data, arc) ||
       arc.entries.len > toolcheck::MAX_ENTRIES { return false; }
    for item, i in arc.entries {
        let key = tar::entry_name(arc, i);
        if item.typeflag == tar::TYPE_FILE {
            if !append(files, base, key, tar::entry_data(data, arc, i), (item.mode & 73) != 0, .File) { return false; }
        } else if item.typeflag == tar::TYPE_DIR {
            if !append(files, base, key, "", false, .Directory) { return false; }
        } else if item.typeflag == '2' {
            let raw = data[item.data_off-512+157..item.data_off-512+257];
            if !append(files, base, key, raw[..tar::cstr_len(raw)], false, .Link) { return false; }
        } else { return false; }
    }
    return true;
}

fn unpack(files: toolpayload::Files&, base: const u8[:], raw: const u8[:], hash: const u8[:], windows: bool) -> bool {
    if raw.len == 0 || raw.len > toolpayload::DOWNLOAD || !pairupdate::hex_digest(hash) { return false; }
    if windows {
        var book = opc::Book { .. };
        if !opc::open_archive(raw, book, toolpayload::DOWNLOAD, toolpayload::EXPANDED) { return false; }
        for entry, i in book.parts {
            let key = opc::name(book, i);
            let kind: toolpayload::Kind = if ends_with(key, "/") { .Directory } else { .File };
            if !append(files, base, key, book.buffer[entry.offset..entry.offset+entry.size], true, kind) { return false; }
        }
    } else if !tarball(files, base, raw) { return false; }
    if !toolpayload::unique(files) { return false; }
    files.archive_hash = hash;
    for name in ["corepack", "node", "npm", "npx"] {
        let key = if windows { str(name, if name == "node" { ".exe" } else { ".cmd" }) } else { str("bin/", name) };
        var found = false;
        for part in files.parts {
            if part.path[..] != key[..] { continue; }
            if part.kind == .Directory || (part.kind == .File && (!part.executable || part.first == part.end)) { return false; }
            if name == "node" {
                if part.kind != .File { return false; }
                files.primary = key[..];
            }
            if files.commands.len > 0 { files.commands.push(','); }
            format(files.commands, "\"", name, "\":\"", key[..], "\"");
            found = true;
            break;
        }
        if !found && (name == "node" || name == "npm") { return false; }
    }
    return true;
}

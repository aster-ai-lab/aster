namespace moli;
import std;
import os;

const MUSL = false;
const VERSION = "1.1.1";
const REPOSITORY = "https://github.com/lexmount/moli";

fn pinned(target: const u8[:]) -> const u8[:] {
    if target == "aarch64-apple-darwin" { return "56deed4634b9c77641ce31f3802b9bb3f32c6d7f28073f73901540429a29864b"; }
    if target == "x86_64-apple-darwin" { return "bb4f80d6a2786909457a66675ec5cd2118038afaaedeac0d90f9911427d38f56"; }
    if target == "aarch64-unknown-linux-gnu" { return "549484765476b8dd3fd93ebf59a089e4424425a961c14874974a88bba6d8b5b4"; }
    if target == "x86_64-unknown-linux-gnu" { return "7b3eb9cbbf2cc8bd5ea9ef4a5bdb24cee2df35d26da621216a8b69c2aff3ebaa"; }
    if target == "aarch64-pc-windows-msvc" { return "1f3031a2ad668bc0b235f543b0559be70dd7649ff6ec36f45a44eedd9a43ece7"; }
    if target == "x86_64-pc-windows-msvc" { return "ab87af41cca72531bfc08cff068a8bcf3c9f0f53f15dcdd153e1da547191c87c"; }
    return "";
}

fn target_for(system: const u8[:], arch: const u8[:], musl: bool) -> u8[>..] {
    let cpu = if arch == "arm64" { "aarch64" } else if arch == "amd64" { "x86_64" } else { "" };
    if cpu.len > 0 {
        if system == "darwin" { return str(cpu, "-apple-darwin"); }
        if system == "windows" { return str(cpu, "-pc-windows-msvc"); }
        if system == "linux" && !musl { return str(cpu, "-unknown-linux-gnu"); }
    }
    return str("");
}

fn target() -> u8[>..] {
    var system: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(system) || !host_arch(arch) { return str(""); }
    return target_for(system, arch, MUSL);
}

fn version(raw: const u8[:]) -> const u8[:] {
    let v = trim(raw);
    var i = 0;
    while i < v.len && v[i] == 'v' { i++; }
    return v[i..];
}

fn valid_version(v: const u8[:]) -> bool {
    if v.len == 0 || v.len > 64 || v == "." || v == ".." { return false; }
    for c in v {
        if !ascii::is_alnum(c) && !contains("._-", c) { return false; }
    }
    return true;
}

fn pin(v: const u8[:], platform: const u8[:], override: const u8[:]) -> u8[>..] {
    let known = pinned(platform);
    if !valid_version(v) || known.len == 0 { return str(""); }
    if override.len == 0 && v == VERSION { return str(known); }
    let digest = trim(override);
    if digest.len != 64 { return str(""); }
    for c in digest {
        if !ascii::is_digit(c) && !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F') { return str(""); }
    }
    var result = str(digest);
    to_lower(result[..]);
    return result;
}

namespace config;
import std;
import os;
import path;

fn home() -> u8[>..] {
    var s: u8[>..] = [];
    if !env("HOME", s) || s.len == 0 { env("USERPROFILE", s); }
    return s;
}

fn join_path(dir: const u8[:], file: const u8[:]) -> u8[>..] {
    var result: u8[>..] = [];
    path::join(dir, file, result);
    return result;
}

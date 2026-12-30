// Local and endpoint dictation for the K Desktop Host.
namespace desktopvoice;

import std;
import os;
import json;
import time;
import path;
import sync;
import crypto;
import base64;
import text.unicode;
import aster_os;
import aster_core.config;
import aster_core.config_paths;
import aster_core.store;
import aster_core.store_files;
import aster_core.process;
import aster_core.value;
import .data;
import .harnesses;

const MAX_AUDIO = 16777216;
const SENSE_ID = "sense-voice";
const QWEN_ID = "qwen3-asr";
const FUN_ID = "funasr-nano";

fn supported() -> bool {
    var platform: u8[>..] = [];
    if !host_os(platform) { return false; }
    return platform[..] == "macos" || platform[..] == "darwin" || platform[..] == "linux" || platform[..] == "windows";
}

fn voice_root(state: const u8[:], out: u8[>..]&) {
    out.clear();
    var quick: u8[>..] = [];
    var custom: u8[>..] = [];
    desktopdata::storage_paths(state, quick, custom);
    if custom.len > 0 { out.append(custom[..]); }
    else { out.append(config::join_path(state, "voice")); }
}

fn exe_name(name: const u8[:]) -> u8[>..] {
    var platform: u8[>..] = [];
    if host_os(platform) && platform[..] == "windows" { return str(name, ".exe"); }
    return str(name);
}

fn match_file(entry: dirscan::Entry, name: const u8[:], prefix: const u8[:], suffix: const u8[:]) -> bool {
    if entry.kind != 1 { return false; }
    if name.len > 0 { return entry.name == name; }
    return (prefix.len == 0 || starts_with(entry.name, prefix)) && (suffix.len == 0 || ends_with(entry.name, suffix));
}

fn scan_dir(dir: const u8[:], name: const u8[:], prefix: const u8[:], suffix: const u8[:], out: u8[>..]&) -> bool {
    if stat_kind(dir, false) != 2 { return false; }
    var entries: dirscan::Entry[>..] = [];
    if !dirscan::read(dir, entries) { return false; }
    for entry in entries {
        if match_file(entry, name, prefix, suffix) {
            out.clear();
            out.append(config::join_path(dir, entry.name));
            return true;
        }
    }
    return false;
}

fn scan_tree(root: const u8[:], name: const u8[:], prefix: const u8[:], suffix: const u8[:], out: u8[>..]&) -> bool {
    if scan_dir(root, name, prefix, suffix, out) { return true; }
    var level1: dirscan::Entry[>..] = [];
    if stat_kind(root, false) != 2 || !dirscan::read(root, level1) { return false; }
    for a in level1 {
        if a.kind != 2 { continue; }
        let d1 = config::join_path(root, a.name);
        if scan_dir(d1, name, prefix, suffix, out) { return true; }
        var level2: dirscan::Entry[>..] = [];
        if !dirscan::read(d1, level2) { continue; }
        for b in level2 {
            if b.kind != 2 { continue; }
            let d2 = config::join_path(d1, b.name);
            if scan_dir(d2, name, prefix, suffix, out) { return true; }
            var level3: dirscan::Entry[>..] = [];
            if !dirscan::read(d2, level3) { continue; }
            for c in level3 {
                if c.kind != 2 { continue; }
                if scan_dir(config::join_path(d2, c.name), name, prefix, suffix, out) { return true; }
            }
        }
    }
    return false;
}

fn scan_named(dir: const u8[:], name: const u8[:], out: u8[>..]&, depth: i64) -> bool {
    return scan_tree(dir, name, "", "", out);
}

fn scan_prefix(dir: const u8[:], prefix: const u8[:], suffix: const u8[:], out: u8[>..]&, depth: i64) -> bool {
    return scan_tree(dir, "", prefix, suffix, out);
}

fn runtime_binary(root: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    return scan_named(config::join_path(root, "runtime"), exe_name("sherpa-onnx-offline"), out, 4);
}

fn model_ready(root: const u8[:], id: const u8[:]) -> bool {
    let dir = config::join_path(config::join_path(root, "models"), id);
    var model: u8[>..] = [];
    var tokens: u8[>..] = [];
    if id == SENSE_ID {
        if !scan_named(dir, "model.int8.onnx", model, 3) && !scan_named(dir, "model.onnx", model, 3) { return false; }
        if !scan_named(dir, "tokens.txt", tokens, 3) { return false; }
        var punct: u8[>..] = [];
        return scan_prefix(config::join_path(dir, "punct"), "model", ".onnx", punct, 2) ||
            scan_prefix(config::join_path(dir, "punct"), "ct-transformer", ".onnx", punct, 2);
    }
    if id == QWEN_ID {
        return scan_prefix(dir, "conv_frontend", ".onnx", model, 3) &&
            scan_prefix(dir, "encoder", ".onnx", tokens, 3) &&
            scan_prefix(dir, "decoder", ".onnx", model, 3);
    }
    if id == FUN_ID {
        return scan_prefix(dir, "encoder_adaptor", ".onnx", model, 3) &&
            scan_prefix(dir, "llm", ".onnx", tokens, 3);
    }
    return false;
}

fn active_id(state: const u8[:], out: u8[>..]&) {
    out.clear();
    var model: u8[>..] = [];
    desktopdata::voice_model_id(state, model);
    if model[..] == QWEN_ID || model[..] == FUN_ID || model[..] == SENSE_ID { out.append(model[..]); }
    else { out.append(SENSE_ID); }
}

fn model_name(id: const u8[:]) -> const u8[:] {
    if id == QWEN_ID { return "Qwen3-ASR 0.6B (int8)"; }
    if id == FUN_ID { return "Fun-ASR-Nano (int8)"; }
    return "SenseVoice-Small + Punctuation";
}

fn model_bytes(id: const u8[:]) -> i64 {
    if id == QWEN_ID { return 878702423; }
    if id == FUN_ID { return 841730611; }
    return 227720639;
}

fn runtime_bytes() -> i64 {
    var platform: u8[>..] = [];
    host_os(platform);
    if platform[..] == "windows" { return 30850705; }
    if platform[..] == "linux" { return 27264882; }
    return 43399439;
}

fn append_model(out: u8[>..]&, root: const u8[:], id: const u8[:], active: const u8[:], first: bool&) {
    if !first { out.push(','); }
    first = false;
    format(out, "{\"id\":", value::quoted(id)[..], ",\"name\":", value::quoted(model_name(id))[..],
        ",\"description\":\"\",\"downloadBytes\":", model_bytes(id),
        ",\"installed\":", model_ready(root, id), ",\"installedBytes\":0,\"active\":", id == active,
        ",\"nativePunctuation\":", id != SENSE_ID, "}");
}

fn status(state: const u8[:], out: u8[>..]&) {
    out.clear();
    var root: u8[>..] = [];
    voice_root(state, root);
    var active: u8[>..] = [];
    active_id(state, active);
    var runtime: u8[>..] = [];
    let has_runtime = runtime_binary(root[..], runtime);
    let installed = model_ready(root[..], active[..]);
    var endpoint: u8[>..] = [];
    var cleanup: u8[>..] = [];
    desktopdata::voice_urls(state, endpoint, cleanup);
    let ready = endpoint.len > 0 || (has_runtime && installed);
    let mode = if endpoint.len > 0 { "endpoint" } else if ready { "local" } else { "uninstalled" };
    var download = model_bytes(active[..]);
    if !has_runtime { download += runtime_bytes(); }
    format(out, "{\"supported\":", supported(), ",\"installed\":", installed,
        ",\"installing\":false,\"ready\":", ready, ",\"mode\":", value::quoted(mode)[..],
        ",\"modelName\":", value::quoted(model_name(active[..]))[..],
        ",\"downloadBytes\":", download, ",\"installedBytes\":0,\"error\":null,\"activeModelId\":",
        value::quoted(active[..])[..], ",\"models\":[");
    var first = true;
    append_model(out, root[..], SENSE_ID, active[..], first);
    append_model(out, root[..], QWEN_ID, active[..], first);
    append_model(out, root[..], FUN_ID, active[..], first);
    format(out, "],\"languageHint\":", endpoint.len > 0 || active[..] != QWEN_ID,
        ",\"cleanup\":", cleanup.len > 0, "}");
}

fn sha256_file(file: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    let info, ok = os::lstat(file);
    if !ok || info.kind != 1 || info.size < 0 { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var hasher = crypto::sha256_init();
    var chunk: u8[>..] = [];
    loop {
        chunk.clear();
        let n = os_reader::read(fd, chunk, 65536);
        if n < 0 { return false; }
        if n == 0 { break; }
        crypto::sha256_update(hasher, chunk);
    }
    crypto::sha256_hex(crypto::sha256_final(hasher), out);
    return out.len == 64;
}

fn download(url: const u8[:], dest: const u8[:], sha: const u8[:], message: u8[>..]&) -> bool {
    var curl: u8[>..] = [];
    if !desktopharness::find_on_path(exe_name("curl"), curl) && !desktopharness::find_on_path("curl", curl) {
        message.append("curl is required to download the voice engine");
        return false;
    }
    var argv: u8[>..] = [];
    argv.append(curl[..]); argv.push(0);
    argv.append("-L\0--fail\0--retry\0"); argv.append("2\0-o\0");
    argv.append(dest); argv.push(0);
    argv.append(url); argv.push(0);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    if process::run(argv[..], path::dir(dest), " ", 3600000, 65536, sync::cancel_token_none(), stdout, stderr) != 0 {
        message.append("Voice download failed");
        return false;
    }
    var digest: u8[>..] = [];
    if !sha256_file(dest, digest) || digest[..] != sha {
        delete_file(dest);
        message.append("Voice download checksum mismatch");
        return false;
    }
    return true;
}

fn extract(archive: const u8[:], dest: const u8[:], message: u8[>..]&) -> bool {
    if !os::make_dir_all(dest) { message.append("Cannot create voice directory"); return false; }
    var tar: u8[>..] = [];
    if !desktopharness::find_on_path(exe_name("tar"), tar) && !desktopharness::find_on_path("tar", tar) {
        message.append("tar is required to unpack the voice engine");
        return false;
    }
    var argv: u8[>..] = [];
    argv.append(tar[..]); argv.push(0);
    argv.append("-xjf\0");
    argv.append(archive); argv.push(0);
    argv.append("-C\0");
    argv.append(dest); argv.push(0);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    if process::run(argv[..], dest, " ", 600000, 65536, sync::cancel_token_none(), stdout, stderr) != 0 {
        message.append("Voice archive extract failed");
        return false;
    }
    return true;
}

fn runtime_url(url: u8[>..]&, sha: u8[>..]&) {
    var platform: u8[>..] = [];
    host_os(platform);
    url.clear(); sha.clear();
    if platform[..] == "windows" {
        url.append("https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-win-x64-shared-MT-Release-no-tts.tar.bz2");
        sha.append("e1536db1fcd1dde829f3cf26dfdbf60909aee6984983f6cd16b03b1352ac43fc");
        return;
    }
    if platform[..] == "linux" {
        url.append("https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-linux-x64-shared-no-tts.tar.bz2");
        sha.append("c16987540bc90cd10bab271023b2dcfb0864892b5af74cb1c9a9c7f1c4efe3af");
        return;
    }
    url.append("https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-osx-universal2-shared-no-tts.tar.bz2");
    sha.append("9fa9f41b28b961a32ff538ae640dd54f7e92c3c2942d1a41728f36153e747ce5");
}

fn install_asset(root: const u8[:], dest: const u8[:], url: const u8[:], sha: const u8[:], message: u8[>..]&) -> bool {
    if !os::make_dir_all(root) { message.append("Cannot create voice directory"); return false; }
    let archive = config::join_path(root, str(".download-", time::now_unix(), ".tar.bz2"));
    if !download(url, archive, sha, message) { return false; }
    let ok = extract(archive, dest, message);
    delete_file(archive);
    return ok;
}

fn install(state: const u8[:], model_id: const u8[:], out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    if !supported() { message.append("Voice is not supported on this platform"); return false; }
    var active: u8[>..] = [];
    if model_id.len > 0 { active.append(model_id); } else { active_id(state, active); }
    if active[..] != SENSE_ID && active[..] != QWEN_ID && active[..] != FUN_ID {
        message.append("Unknown voice model");
        return false;
    }
    var root: u8[>..] = [];
    voice_root(state, root);
    var runtime: u8[>..] = [];
    if !runtime_binary(root[..], runtime) {
        var url: u8[>..] = [];
        var sha: u8[>..] = [];
        runtime_url(url, sha);
        if !install_asset(root[..], config::join_path(root, "runtime"), url[..], sha[..], message) { return false; }
    }
    let dir = config::join_path(config::join_path(root, "models"), active[..]);
    if !model_ready(root[..], active[..]) {
        if active[..] == SENSE_ID {
            if !install_asset(root[..], dir,
                "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2",
                "7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e", message) { return false; }
            var punct: u8[>..] = [];
            if !scan_prefix(config::join_path(dir, "punct"), "model", ".onnx", punct, 2) {
                if !install_asset(root[..], config::join_path(dir, "punct"),
                    "https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8.tar.bz2",
                    "c0d5aa5f8eeb686032345e180bedf39319dc2e0556781c6264bcadba8328a6e1", message) { return false; }
            }
        } else if active[..] == QWEN_ID {
            if !install_asset(root[..], dir,
                "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2",
                "393f8a14e2f5fb96746aaab342997a40641001fbd5bf9592a080a8329178ee96", message) { return false; }
        } else {
            if !install_asset(root[..], dir,
                "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-funasr-nano-int8-2025-12-30.tar.bz2",
                "eb43d7ccc2e86b243f6a03b7df361033dda66db9523d1a92bf6aca2b50c9476b", message) { return false; }
        }
    }
    if !model_ready(root[..], active[..]) {
        message.append("Downloaded voice archives did not contain the expected model files");
        return false;
    }
    status(state, out);
    return true;
}

fn uninstall(state: const u8[:], model_id: const u8[:], out: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    voice_root(state, root);
    if model_id.len > 0 {
        if model_id != SENSE_ID && model_id != QWEN_ID && model_id != FUN_ID { return false; }
        let dir = config::join_path(config::join_path(root, "models"), model_id);
        if stat_kind(dir, false) == 2 && !remove_dir_all(dir) { return false; }
        if !model_ready(root[..], SENSE_ID) && !model_ready(root[..], QWEN_ID) && !model_ready(root[..], FUN_ID) {
            let runtime = config::join_path(root, "runtime");
            if stat_kind(runtime, false) == 2 { remove_dir_all(runtime); }
        }
    } else if stat_kind(root, false) == 2 && !remove_dir_all(root) {
        return false;
    }
    status(state, out);
    return true;
}

fn parse_sherpa(log: const u8[:], out: u8[>..]&) {
    out.clear();
    for line in split(log, '\n') {
        let trimmed = trim(line);
        let brace = find(trimmed, "{");
        if brace < 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let parsed, err = json::parse(trimmed[brace..], nodes, decoded);
        if err.len == 0 {
            let text = value::text(parsed, "text");
            if text.len > 0 {
                var copy_text = str(text);
                out.clear();
                out.append(copy_text);
            }
        }
    }
}

fn transcribe(state: const u8[:], params: json::Node?, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    let audio = value::text(params, "audioBase64");
    if audio.len == 0 { message.append("Audio payload is required"); return false; }
    var wav: u8[>..] = [];
    if !base64::decode_strict(wav, audio) || wav.len < 44 || wav.len > MAX_AUDIO {
        message.append("Invalid base64 audio payload");
        return false;
    }
    var endpoint: u8[>..] = [];
    var cleanup: u8[>..] = [];
    desktopdata::voice_urls(state, endpoint, cleanup);
    let started = time::now_unix();
    var text: u8[>..] = [];
    if endpoint.len > 0 {
        if !post_audio(endpoint[..], wav, text, message) { return false; }
    } else {
        var root: u8[>..] = [];
        voice_root(state, root);
        var active: u8[>..] = [];
        active_id(state, active);
        var binary: u8[>..] = [];
        if !runtime_binary(root[..], binary) || !model_ready(root[..], active[..]) {
            message.append("Local voice model is not installed");
            return false;
        }
        let clip = config::join_path(root, str("clip-", time::now_unix(), ".wav"));
        if !write_file(clip, wav) { message.append("Cannot stage voice audio"); return false; }
        var argv: u8[>..] = [];
        argv.append(binary[..]); argv.push(0);
        let dir = config::join_path(config::join_path(root, "models"), active[..]);
        var model: u8[>..] = [];
        var tokens: u8[>..] = [];
        if active[..] == SENSE_ID {
            if !scan_named(dir, "model.int8.onnx", model, 3) { scan_named(dir, "model.onnx", model, 3); }
            scan_named(dir, "tokens.txt", tokens, 3);
            argv.append(str("--sense-voice-model=", model[..])); argv.push(0);
            argv.append(str("--tokens=", tokens[..])); argv.push(0);
            argv.append("--sense-voice-use-itn=true\0--sense-voice-language=auto\0");
        } else if active[..] == QWEN_ID {
            var frontend: u8[>..] = [];
            var encoder: u8[>..] = [];
            var decoder: u8[>..] = [];
            scan_prefix(dir, "conv_frontend", ".onnx", frontend, 3);
            scan_prefix(dir, "encoder", ".onnx", encoder, 3);
            scan_prefix(dir, "decoder", ".onnx", decoder, 3);
            argv.append(str("--qwen3-asr-conv-frontend=", frontend[..])); argv.push(0);
            argv.append(str("--qwen3-asr-encoder=", encoder[..])); argv.push(0);
            argv.append(str("--qwen3-asr-decoder=", decoder[..])); argv.push(0);
            argv.append("--qwen3-asr-max-new-tokens=512\0");
        } else {
            var adaptor: u8[>..] = [];
            var llm: u8[>..] = [];
            var embedding: u8[>..] = [];
            scan_prefix(dir, "encoder_adaptor", ".onnx", adaptor, 3);
            scan_prefix(dir, "llm", ".onnx", llm, 3);
            scan_prefix(dir, "embedding", "", embedding, 3);
            argv.append(str("--funasr-nano-encoder-adaptor=", adaptor[..])); argv.push(0);
            argv.append(str("--funasr-nano-llm=", llm[..])); argv.push(0);
            argv.append("--funasr-nano-itn=true\0");
        }
        argv.append("--num-threads=2\0");
        argv.append(clip); argv.push(0);
        var stdout: u8[>..] = [];
        var stderr: u8[>..] = [];
        let code = process::run(argv[..], path::dir(binary), " ", 120000, 1048576, sync::cancel_token_none(), stdout, stderr);
        delete_file(clip);
        if code != 0 { message.append("Voice engine failed"); return false; }
        parse_sherpa(str(stdout[..], "\n", stderr[..]), text);
    }
    format(out, "{\"text\":", value::quoted(text[..])[..], ",\"durationMs\":", max(0, time::now_unix() - started) * 1000, "}");
    return true;
}

fn post_json(url: const u8[:], body: const u8[:], out: u8[>..]&, message: u8[>..]&) -> bool {
    var curl: u8[>..] = [];
    if !desktopharness::find_on_path("curl", curl) {
        message.append("curl is required for the configured voice endpoint");
        return false;
    }
    var argv: u8[>..] = [];
    argv.append(curl[..]); argv.push(0);
    argv.append("-sS\0--fail\0--max-redirs\0"); argv.append("0\0-H\0");
    argv.append("Content-Type: application/json\0-d\0");
    argv.append(body); argv.push(0);
    argv.append(url); argv.push(0);
    var stderr: u8[>..] = [];
    if process::run(argv[..], ".", " ", 30000, 1048576, sync::cancel_token_none(), out, stderr) != 0 {
        message.append("Voice endpoint request failed");
        return false;
    }
    return true;
}

fn post_audio(url: const u8[:], wav: const u8[:], text: u8[>..]&, message: u8[>..]&) -> bool {
    var encoded: u8[>..] = [];
    base64::encode(encoded, wav);
    let body = str("{\"audio\":\"", encoded[..], "\"}");
    var raw: u8[>..] = [];
    if !post_json(url, body, raw, message) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, err = json::parse(raw, nodes, decoded);
    if err.len != 0 { message.append("Voice endpoint returned invalid JSON"); return false; }
    text.append(value::text(parsed, "text"));
    return true;
}

fn cleanup(state: const u8[:], text: const u8[:], out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    var endpoint: u8[>..] = [];
    var url: u8[>..] = [];
    desktopdata::voice_urls(state, endpoint, url);
    if url.len == 0 || trim(text).len == 0 {
        format(out, "{\"text\":", value::quoted(text)[..], "}");
        return true;
    }
    let body = str("{\"messages\":[{\"role\":\"system\",\"content\":\"Correct the transcript.\"},{\"role\":\"user\",\"content\":",
        value::quoted(text)[..], "}],\"temperature\":0,\"stream\":false}");
    var raw: u8[>..] = [];
    if !post_json(url[..], body, raw, message) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, err = json::parse(raw, nodes, decoded);
    var cleaned: u8[>..] = [];
    cleaned.append(text);
    if err.len == 0 {
        let marker = find(raw, "\"content\":");
        if marker >= 0 {
            var content_nodes: json::Node[>..] = [];
            var content_decoded: u8[>..] = [];
            let snippet, snip_err = json::parse(raw, content_nodes, content_decoded);
            if snip_err.len == 0 {
                let choices = json::member(snippet, "choices");
                let first = json::member(choices, "0");
                let content = value::text(json::member(first, "message"), "content");
                if content.len > 0 {
                    var next: u8[>..] = [];
                    next.append(content);
                    cleaned.clear();
                    cleaned.append(next[..]);
                }
            }
        }
    }
    format(out, "{\"text\":", value::quoted(cleaned[..])[..], "}");
    return true;
}

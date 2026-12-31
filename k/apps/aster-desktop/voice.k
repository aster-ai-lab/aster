namespace desktopvoice;
import std;
import os;
import json;
import path;
import sync;
import base64;
import aster_core.process;
import aster_core.value;

fn transcribe(params: json::Node?, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear();
    message.clear();
    let audio = value::text(params, "audioBase64");
    var wav: u8[>..] = [];
    if audio.len > 22369624 || !base64::decode_strict(wav, audio) || wav.len < 44 || wav.len > 16777216 {
        message.append("Invalid base64 audio payload");
        return false;
    }
    var dir: u8[>..] = [];
    var platform: u8[>..] = [];
    if !resource_dir(dir) || !host_os(platform) {
        message.append("Cannot locate built-in KAsr");
        return false;
    }
    var binary: u8[>..] = [];
    if ends_with(dir[..], "/Contents/Resources/") {
        path::join(dir[..], "../MacOS/kasr-desktop", binary);
    } else {
        path::join(dir[..], if platform[..] == "windows" { "kasr-desktop.exe" } else { "kasr-desktop" }, binary);
    }
    if stat_kind(binary[..], false) != 1 {
        message.append("Built-in KAsr is missing. Reinstall the application.");
        return false;
    }
    var argv = copy(binary);
    argv.push(0);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run(argv[..], path::dir(binary), wav[..], 120000, 1048576, sync::cancel_token_none(), stdout, stderr);
    if code != 0 {
        message.append(if code == 2 { "Expected up to 60 seconds of 16 kHz mono PCM16 WAV" } else { "Built-in KAsr failed to transcribe audio" });
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, error = json::parse(stdout, nodes, decoded);
    let text, valid_text = json::as_string(json::member(result, "text"));
    let ms, valid_ms = json::as_i64(json::member(result, "durationMs"));
    if error.len > 0 || !valid_text || !valid_ms || ms < 0 {
        message.append("Invalid KAsr response");
        return false;
    }
    format(out, "{\"text\":", value::quoted(text)[..], ",\"durationMs\":", ms, "}");
    return true;
}

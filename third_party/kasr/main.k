// One recording per child. Audio stays in memory and the pipe closes at EOF.
import std;
import os;
import time;
import json;
import kasr;
import src.model;
import src.audio;

// Same transport ceiling as desktopvoice::transcribe, including RIFF metadata.
const MAX_WAV = 16777216;

fn receive(wav: u8[>..]&) -> bool {
    var chunk: u8[>..] = [];
    while wav.len <= MAX_WAV {
        chunk.clear();
        if !read_stdin(chunk, min(65536, MAX_WAV + 1 - wav.len)) { break; }
        if chunk.len == 0 { break; }
        wav.append(chunk[..]);
    }
    return wav.len <= MAX_WAV && kasr::valid_utterance(audio::wav(wav[..]).len);
}

fn main() {
    let started = time::monotonic_ns();
    let a = args();
    if a.len == 2 && a[1] == "--license" {
        print(embed_file("NOTICE"));
        print(embed_file("COPYING"));
        return;
    }
    if a.len > 2 || (a.len == 2 && a[1] != "--check") {
        print("{\"error\":\"invalid_arguments\"}");
        exit(2);
    }
    var wav: u8[>..] = [];
    if a.len == 1 && !receive(wav) {
        print("{\"error\":\"invalid_audio\"}");
        exit(2);
    }
    var recognizer = model::Model{};
    if !kasr::load_weights(recognizer, embed_file("zh.tzf")) {
        print("{\"error\":\"invalid_model\"}");
        exit(3);
    }
    if a.len == 2 {
        print("{\"ready\":true}");
        return;
    }
    var text: u8[>..] = [];
    if !kasr::transcribe_wav(recognizer, wav[..], text) {
        print("{\"error\":\"decode_failed\"}");
        exit(1);
    }
    let elapsed = (time::monotonic_ns() - started) / 1000000;
    var result: u8[>..] = [];
    result.append("{\"text\":");
    json::format_string(result, text[..]);
    format(result, ",\"durationMs\":", elapsed, "}");
    print(result[..]);
}

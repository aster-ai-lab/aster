// Library entry point. Keep one recognizer per serial decoding worker.
namespace kasr;

import std;
import src.model;
import src.audio;
import src.kasr;

fn ready(recognizer: const model::Model&) -> bool {
    return recognizer.weights.len == 795;
}

fn load_weights(recognizer: model::Model&, bytes: const u8[:]) -> bool {
    if ready(recognizer) { return false; }
    return model::load(recognizer, bytes) && ready(recognizer);
}

// The one-shot path bounds work and accepts only whole 16 kHz mono samples.
// The streaming API remains available for longer input.
fn valid_utterance(size_bytes: i64) -> bool
    ensures exact: result == (size_bytes > 0 && size_bytes <= 1920000 && size_bytes % 2 == 0)
    ensures duration: !result || (size_bytes / 2 >= 1 && size_bytes / 2 <= 960000)
{
    return size_bytes > 0 && size_bytes <= 1920000 && size_bytes % 2 == 0;
}

fn transcribe_wav(recognizer: model::Model&, wav: const u8[:], text: u8[>..]&) -> bool {
    text.clear();
    if !ready(recognizer) { return false; }
    let pcm = audio::wav(wav);
    if !valid_utterance(pcm.len) { return false; }
    var session = Session{};
    if !push(recognizer, session, pcm, text) || !finish(recognizer, session, text) {
        text.clear();
        return false;
    }
    return true;
}

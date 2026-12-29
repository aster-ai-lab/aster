// Explicit generation uses the same SDK tool lease and permission prompts
// as other direct calls. Do not send a media request to a chat model.
import std;
import sync;
import aster_core;
import aster_core.media_tools;
import aster_sdk.direct;

fn media_call(source: const agent::Run&, binding: const media_tools::Binding&, prompt: const u8[:],
              image: const u8[:], video: bool, totals: agent::Usage&, answer: u8[>..]&) -> bool {
    var current = copy(source);
    current.direct = true;
    let payload = media_tools::arguments(binding, prompt, image);
    var call = model::Call { .. };
    call.name = binding.name;
    format(call.id, "media_", store::unique()[..]);
    var raw: u8[>..] = [];
    var declined = false;
    var exit_status = -1;
    var details: u8[>..] = [];
    var diff: u8[>..] = [];
    if !agent::direct_call(current, call, payload, totals, raw, declined, exit_status, details, false) {
        answer.append(if declined { "Media request was not approved." }
            else { "Media tool failed. Check the configured server before retrying." });
        agent::tool_close(current, call, payload, false, exit_status, answer, diff, "");
        return false;
    }
    let url = media_tools::result(raw, video);
    if url.len == 0 {
        answer.append("The media tool returned no usable HTTPS result.");
        agent::tool_close(current, call, payload, false, exit_status, answer, diff, "");
        return false;
    }
    agent::tool_close(current, call, payload, true, exit_status, url, diff, "");
    answer.append(url[..]);
    return true;
}

fn generate_media(run: const agent::Run&, text: const u8[:], totals: agent::Usage&) -> u8[>..] {
    let verb, arg = commands::parts(text);
    let movie = verb == "/imagine-video";
    var chosen = media_tools::Binding { .. };
    if !media_tools::resolve(run.remote, movie, chosen) {
        return str("Connect one compatible ", if movie { "image_to_video" } else { "image_gen" }, " MCP tool to use ", verb, ".");
    }
    var source: u8[>..] = [];
    let url, tail = commands::parts(arg);
    let supplied = movie && media_tools::web_link(url);
    if supplied && (tail.len == 0 || chosen.image.len == 0) {
        return str("Provide an image URL and description to a video tool with an image input.");
    }
    if supplied { source.append(url); }
    else if movie && chosen.image.len > 0 {
        var still = media_tools::Binding { .. };
        if !media_tools::resolve(run.remote, false, still) {
            return str("This video tool needs an image. Supply an HTTPS image URL or connect one image_gen tool.");
        }
        if !media_call(run, still, arg, "", false, totals, source) { return str(source[..]); }
        if sync::cancel_token_is_canceled(run.cancel) { return []; }
    }
    var answer: u8[>..] = [];
    if !media_call(run, chosen, if supplied { tail } else { arg }, source, movie, totals, answer) {
        if !supplied && source.len > 0 { format(answer, "\nGenerated source image: ", source[..]); }
        return str(answer[..]);
    }
    return str(if movie { "Video ready\n" } else { "Image ready\n" }, answer[..]);
}

thread_fn media_worker(run: agent::Run, text: u8[]) {
    var totals = agent::Usage { .. };
    let result = generate_media(run, text, totals);
    let cancelled = sync::cancel_token_is_canceled(run.cancel);
    if !cancelled { agent::post(agent::Event { kind: agent::TEXT, owner: run.owner, data: result[..], .. }); }
    agent::post(agent::Event { kind: agent::FINISHED, owner: run.owner,
        key: if cancelled { "cancelled" } else { "end_turn" }, data: agent::usage_payload(totals)[..], usage: totals, .. });
}

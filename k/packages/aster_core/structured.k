// Auxiliary calls never have working directory tools. Chat session titles
// use the same single forced tool as the reference client when supported.
namespace structured;
import std;
import json;
import sync;
import text.unicode;
import .turn;
import .transport;
import .value;
import .config;

fn is_glm_model(model_id: const u8[:]) -> bool {
    return starts_with(model_id, "glm-5.2") || starts_with(model_id, "glm-5.3") ||
        starts_with(model_id, "glm-4.") || starts_with(model_id, "zhipu/glm-");
}

fn directive(run: const agent::Run&, name: const u8[:], schema: const u8[:]) -> u8[>..] {
    let provider = config::connection(run.provider, run.model);
    let protocol = config::protocol_of(provider);
    let anthropic = protocol == "anthropic";
    let responses = protocol == "openai-responses";
    let tool = value::quoted(name);
    let fn_name = str("\"name\":", tool[..]);
    if anthropic {
        // Extended thinking accepts only auto/none tool_choice. Disable it
        // explicitly for compatible gateways (e.g. Qwen), preserve for GLM.
        let suffix = if !is_glm_model(run.model.id) && !model::kimi_requires_automatic_tools(run.model.id, provider.url) {
            ",\"thinking\":{\"type\":\"disabled\"}"
        } else { "" };
        return str(",\"tools\":[{", fn_name[..], ",\"input_schema\":", schema, "}],\"tool_choice\":{\"type\":\"tool\",", fn_name[..], "}", suffix);
    }
    if responses {
        return str(",\"tools\":[{\"type\":\"function\",", fn_name[..], ",\"parameters\":", schema,
            "}],\"tool_choice\":{\"type\":\"function\",", fn_name[..], "}");
    }
    return str(",\"tools\":[{\"type\":\"function\",\"function\":{", fn_name[..], ",\"parameters\":", schema,
        "}}],\"tool_choice\":{\"type\":\"function\",\"function\":{", fn_name[..], "}}");
}

fn counted(run: const agent::Run&, instruction: const u8[:], request: const u8[:], name: const u8[:], schema: const u8[:], totals: agent::Usage&) -> u8[>..] {
    let message = str("{\"role\":\"user\",\"content\":", value::quoted(request)[..], "}");
    let tool = directive(run, name, schema);
    var reply = model::Completion { .. };
    var detail: u8[>..] = [];
    let provider = config::connection(run.provider, run.model);
    let protocol = config::protocol_of(provider);
    // k3.2-flash accepts ordinary chat tools but rejects the forced
    // session_title call. Use the same JSON schema without a failed attempt.
    let title_tool = protocol == "openai" && name == "session_title" && run.model.id[..] != "k3.2-flash";
    let native_json = (!title_tool && protocol != "anthropic" && protocol != "openai-responses") ||
        model::kimi_requires_automatic_tools(run.model.id, provider.url);
    if protocol == "gemini" {
        if !model::infer(run, message, reply, totals, false, run.cancel, detail, false, instruction, false, false, schema) ||
            reply.refused || reply.limited || reply.invalid_name || reply.calls.len > 0 { return str(""); }
        return str(trim(reply.text[..]));
    }
    if !native_json && model::infer(run, message, reply, totals, false, run.cancel, detail, false, instruction, false, false, tool) {
        if !reply.refused && !reply.limited && !reply.invalid_name && reply.calls.len == 1 && reply.calls[0].name[..] == name {
            return model::arguments(reply, 0);
        }
        return str("");
    }
    // Some chat providers reject forcing a tool during reasoning. Only
    // retry unsupported request shapes with the same model and no tools.
    if (!native_json && totals.last_status != 400 && totals.last_status != 422) || sync::cancel_token_is_canceled(run.cancel) { return str(""); }
    var fallback = model::Completion { .. };
    var error: u8[>..] = [];
    let as_json = str(instruction, "\nNo tools. Return just one JSON value conforming to this schema. Do not use code fences.\n", schema);
    if !model::infer(run, message, fallback, totals, false, run.cancel, error, false, as_json, false, false) ||
        fallback.refused || fallback.limited || fallback.invalid_name || fallback.calls.len > 0 { return str(""); }
    return str(trim(fallback.text[..]));
}

// The ACP reader owns the catalog. Network workers return only the selected
// capability record, never authorization, other model names or error bodies.
import std;
import aster_http;
import json;
import url;
import http.client;
import aster_core;
import .protocol;

fn select_metadata(input: const u8[:], model: const u8[:]) -> u8[>..] {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let response, err = json::parse(input, nodes, strings);
    if err.len > 0 || !value::is_object(response) { return str(""); }
    var rows = json::member(response, "data");
    if !rows { rows .= json::member(response, "models"); }
    if !rows {
        if input.len <= 65536 && (value::text(response, "id") == model || value::text(response, "name") == str("models/", model)[..]) {
            return value::encode(response);
        }
        return str("");
    }
    if !value::is_array(rows) { return str(""); }
    guard rows else { return str(""); }
    json::each(rows) { item =>
        var found = false;
        for key in ["id", "slug", "modelId", "displayModelId"] {
            if value::text(item, key) == model { found = true; }
        }
        let aliases = json::member(item, "aliases");
        if aliases && value::is_array(aliases) {
            json::each(aliases) { alias =>
                let name, valid = json::as_string(alias);
                if valid && name == model { found = true; }
            }
        }
        if found {
            let raw = value::encode(item);
            if raw.len <= 65536 { return raw; }
            return str("");
        }
    }
    return str("");
}

thread_fn discover_model(index: i64, base: config::Provider, model: config::Model) {
    var req = http::Request { timeout_ms: 12000, connect_timeout_ms: 3000, max_response_bytes: 4194304, .. };
    var response = http::Response { .. };
    var error: u8[>..] = [];
    var selected: u8[>..] = [];
    let p = config::connection(base, model);
    let protocol = config::protocol_of(p);
    let anthropic = protocol == "anthropic";
    let gemini = protocol == "gemini";
    let cursor = protocol == "cursor";
    let headers = config::request_headers(p, model, "");
    if cursor {
        req.method.clear();
        req.method.append("POST");
        if model::cursor_destination(req, p, headers, true) { req.body.append("""{"customModelIds":[]}"""); }
    } else if gemini {
        if !model::gemini_url(req, p.url, model.id, false, true) { req.url.clear(); }
    } else {
        let base_url = model::api_url(p, protocol, true);
        if base_url.len <= req.url.cap { req.url.append(base_url[..]); }
        if anthropic {
            var member = str("/");
            url::percent_encode(model.id, member);
            if req.url.len + member.len <= req.url.cap { req.url.append(member[..]); }
            else { req.url.clear(); }
        }
    }
    var target = http::ParsedUrl { .. };
    if http::parse_url(req.url, target) && !p.unavailable && p.key[..] != "替换为你的密钥" {
        req.allow_private = target.host[..] == "127.0.0.1" || target.host[..] == "localhost" || target.host[..] == "::1";
        req.headers.append("Accept: application/json\r\n");
        if anthropic {
            if !http::header_blob_has(headers, "anthropic-version") { req.headers.append("anthropic-version: 2023-06-01\r\n"); }
            if p.key.len > 0 && !http::header_blob_has(headers, "x-api-key") { format(req.headers, "x-api-key: ", p.key[..], "\r\n"); }
        } else if gemini {
            if p.key.len > 0 && !http::header_blob_has(headers, "x-goog-api-key") { format(req.headers, "x-goog-api-key: ", p.key[..], "\r\n"); }
        } else if !cursor && p.key.len > 0 && !http::header_blob_has(headers, "Authorization") {
            format(req.headers, "Authorization: Bearer ", p.key[..], "\r\n");
        }
        if !cursor { req.headers.append(headers[..]); }
        if agent_http::request(req, response, error) && response.status == 200 {
            selected.append(select_metadata(response.body, model.id)[..]);
        }
    }
    agent::post(agent::Event { owner: index, kind: agent::MODEL_RESULT, data: selected[..], .. });
}

fn emit_model_catalog(server: const Server&, cat: const config::Catalog&) {
    if server.reader_done { return; }
    let i = server.catalog_owner;
    if i < 0 { notify("_aster/models/update", config::state(cat, cat.current, server.effort)); }
    else { notify_for(server.sessions[i].connection, "_aster/models/update", config::state(cat, server.sessions[i].model, server.sessions[i].effort)); }
}

fn refresh_model(server: Server&, cat: config::Catalog&) {
    if !server.client.model_discovery || !server.client.refresh || server.reader_done { return; }
    server.client.refresh = false;
    let i = server.catalog_owner;
    let index = if i < 0 { cat.current } else { server.sessions[i].model };
    if index < 0 { return; }
    let model: config::Model& = cat.models[index];
    let protocol = config::protocol_of(cat.providers[model.provider]);
    if protocol == "codex" || protocol == "quark" {
        model.discovery = if model.context > 0 || model.control.mode.len > 0 { 2 } else { 3 };
        emit_model_catalog(server, cat);
        return;
    }
    if model.discovery == 0 && server.discovering < 8 {
        server.discovering++;
        model.discovery = 1;
        model.discovery_thread = thread_spawn(discover_model, index, cat.providers[model.provider], model);
    }
    emit_model_catalog(server, cat);
}

fn discovered_model(server: Server&, cat: config::Catalog&, event: const agent::Event&) {
    let model: config::Model& = cat.models[event.owner];
    thread_wait(model.discovery_thread);
    model.discovery_thread = 0;
    server.discovering--;
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, err = json::parse(event.data, nodes, decoded);
    model.discovery = 4;
    if err.len == 0 && value::is_object(data) {
        model.discovery = 3;
        var window = 0;
        for key in ["context_window", "context_length", "max_model_len", "max_input_tokens", "inputTokenLimit", "contextWindow", "max_context_tokens"] {
            if json::member(data, key) { window = value::number(data, key); break; }
        }
        if window > 0 && window <= 4294967295 {
            model.context = window;
            model.reported_context = true;
            model.discovery = 2;
        }
        var control = config::Control { .. };
        let protocol = config::protocol_of(cat.providers[model.provider]);
        if protocol == "cursor" {
            model.control = config::Control { mode: "preset", .. };
            model.discovery = 2;
        } else if config::reported_control(data, control) {
            if protocol == "gemini" || protocol == "anthropic" {
                control.mode.clear();
                control.mode.append(if protocol == "gemini" { "thinking_level" } else { "output_config" });
            }
            if control.preferred.len == 0 && config::supports(control, model.control.preferred) {
                control.preferred = model.control.preferred;
            }
            model.control = control;
            model.discovery = 2;
        }
    }
    emit_model_catalog(server, cat);
}

// Local connection checks return model identifiers or a stable status.
// Provider response bodies and authorization headers never enter the RPC result.
namespace desktopproviders;

import std;
import json;
import http.client;
import aster_http;
import aster_core.config;
import aster_core.provider_url;
import aster_core.value;

fn probe(input: const u8[:], out: u8[>..]&) -> const u8[:] {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let params, err = json::parse(input, nodes, strings);
    if err.len > 0 || !value::fields(params, " protocol endpoint apiKey ") { return "invalid"; }
    let endpoint = value::text(params, "endpoint");
    let protocol = value::text(params, "protocol");
    let key = value::text(params, "apiKey");
    if protocol != "openai" && protocol != "openai-responses" && protocol != "anthropic" && protocol != "glm" && protocol != "gemini" { return "invalid"; }
    var p = config::Provider { .. };
    if endpoint.len == 0 || endpoint.len > p.url.cap || key.len == 0 || key.len > p.key.cap { return "invalid"; }
    for c in endpoint { if c <= 32 || c == 127 || contains("?#@\\", c) { return "invalid"; } }
    for c in key { if c <= 32 || c >= 127 { return "invalid"; } }
    p.url.append(endpoint);
    p.key.append(key);
    var req = http::Request { timeout_ms: 10000, connect_timeout_ms: 3000, max_response_bytes: 1048576, follow_redirects: false, .. };
    let gemini = protocol == "gemini";
    if gemini {
        while p.url.len > 0 && p.url[p.url.len - 1] == '/' { p.url.pop(); }
        if p.url.len + 15 > req.url.cap { return "invalid"; }
        req.url.append(p.url);
        if !ends_with(p.url, "/models") {
            if !ends_with(p.url, "/v1") && !ends_with(p.url, "/v1beta") { req.url.append("/v1beta"); }
            req.url.append("/models");
        }
    } else {
        let url = model::api_url(p, protocol, true);
        if url.len > req.url.cap { return "invalid"; }
        req.url.append(url);
    }
    var target = http::ParsedUrl { .. };
    if !http::parse_url(req.url, target) { return "invalid"; }
    req.allow_private = target.host[..] == "localhost" || target.host[..] == "127.0.0.1" || target.host[..] == "::1";
    if !target.is_https && !req.allow_private { return "invalid"; }
    req.headers.append("Accept: application/json\r\n");
    if protocol == "anthropic" { format(req.headers, "anthropic-version: 2023-06-01\r\nx-api-key: ", key, "\r\n"); }
    else if gemini { format(req.headers, "x-goog-api-key: ", key, "\r\n"); }
    else { format(req.headers, "Authorization: Bearer ", key, "\r\n"); }
    var response = http::Response { .. };
    var error: u8[>..] = [];
    if !agent_http::request(req, response, error) { return "unreachable"; }
    if response.status == 401 { return "unauthorized"; }
    if response.status == 403 { return "forbidden"; }
    if response.status == 429 { return "rateLimited"; }
    if response.status != 200 { return "unsupported"; }
    return model_ids(response.body, gemini, p.key, out);
}

fn model_ids(data: const u8[:], gemini: bool, key: const u8[:], out: u8[>..]&) -> const u8[:] {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let body, err = json::parse(data, nodes, strings);
    if err.len > 0 || !value::is_object(body) { return "unsupported"; }
    let rows = json::member(body, if gemini { "models" } else { "data" });
    if !value::is_array(rows) { return "unsupported"; }
    guard rows else { return "unsupported"; }
    var known: u8[>..] = [];
    known.push(0);
    var count = 0;
    var entry = rows.first;
    while entry {
        let row .= entry;
        entry .= entry.next;
        let raw = value::text(row, if gemini { "name" } else { "id" });
        let id = if gemini && starts_with(raw, "models/") { raw[7..] } else { raw };
        if id.len == 0 || id.len > 160 || id == key { continue; }
        var valid = true;
        for c in id {
            if !(c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || contains("_./:@+-", c)) { valid = false; break; }
        }
        if !valid || find(known, str("\0", id, "\0")[..]) >= 0 { continue; }
        if count >= 1024 { return "unsupported"; }
        known.append(id);
        known.push(0);
        if count > 0 { out.push(','); }
        out.append(value::quoted(id));
        count++;
    }
    return "available";
}

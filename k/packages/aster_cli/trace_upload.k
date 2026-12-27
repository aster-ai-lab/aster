// A trace contains the full session. Use the selected account's placement
// policy and credentials. Never send it to the model provider.
namespace traceupload;
import std;
import os;
import toml;
import json;
import http.client;
import aster_http;
import aster_json;
import .host_service;
import .privacy;

// A skipped upload is a local export. An attempted upload without a matching
// receipt is a failed operation, even if we saved the local archive.
fn send(id: const u8[:], data: const u8[:], doc: toml::Doc&, url: u8[>..]&, reason: u8[>..]&) -> bool {
    for name in ["GROK_TELEMETRY_GCS_BUCKET", "GROK_TRACE_UPLOAD_BUCKET", "GROK_TRACE_UPLOAD_URL",
                 "GROK_TRACE_UPLOAD_ENDPOINT_URL", "GROK_TRACE_UPLOAD_CREDENTIALS_FILE", "GROK_TRACE_UPLOAD_CREDENTIALS"] {
        var setting: u8[>..] = [];
        if env(name, setting) && trim(setting).len > 0 {
            reason.append("custom_trace_destination_unavailable");
            return true;
        }
    }
    for name in ["trace_upload_bucket", "trace_upload_url", "trace_upload_endpoint_url",
                 "trace_upload_credentials_file", "trace_upload_credentials"] {
        if toml::has(doc, str("endpoints.", name)) {
            reason.append("custom_trace_destination_unavailable");
            return true;
        }
    }
    if data.len > 52428800 { reason.append("multipart_required"); return true; }
    var req = http::Request { timeout_ms: 60000, connect_timeout_ms: 5000, max_response_bytes: 1048576, .. };
    defer secure_zero(req.headers[..]);
    var base: u8[>..] = [];
    var deployment = false;
    if !host_service::prepare(req, base, deployment) || base.len + 8 > req.url.cap {
        reason.append("account_policy_unavailable");
        return true;
    }
    if req.headers.len == 0 { reason.append("no_credentials"); return true; }
    var profile: u8[>..] = [];
    let status = host_service::authenticated(base, req.headers, "GET", "/user", "", profile);
    if status != 200 { reason.append("account_policy_unavailable"); return true; }
    let pref = privacy::profile(profile);
    if pref.access == .Zdr || pref.opt_out { reason.append("retention_disabled"); return true; }
    if pref.access != .Editable && pref.access != .Admin { reason.append("account_policy_unavailable"); return true; }
    let object = str(id, "/trace_export.tar.gz");
    req.method.clear();
    req.method.append("POST");
    req.url.append(base[..]);
    req.url.append("/storage");
    format(req.headers, "Content-Type: application/gzip\r\nX-Storage-Path: ", object[..], "\r\n");
    req.body.append(data);
    var response = http::Response { .. };
    var error: u8[>..] = [];
    if !agent_http::request(req, response, error) || response.status < 200 || response.status >= 300 {
        reason.append("upload_failed");
        return false;
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, issue = json::parse(response.body, nodes, strings);
    let bucket = value::text(result, "bucket");
    if issue.len > 0 || bucket.len == 0 || bucket.len > 222 || value::text(result, "path") != object[..] ||
        value::number(result, "size", -1) != data.len || value::text(result, "content_type") != "application/gzip" ||
        value::number(result, "generation", -1) < 0 {
        reason.append("invalid_upload_receipt");
        return false;
    }
    for c in bucket {
        if !ascii::is_alnum(c) && !contains("._-", c) { reason.append("invalid_upload_receipt"); return false; }
    }
    format(url, "gs://", bucket, "/", object[..]);
    return true;
}

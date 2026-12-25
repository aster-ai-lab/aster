namespace documents;
import std;
import os;
import json;
import crypto;
import sync;
import aster_office;
import .workspace;
import .turn;
import .value;
import .store;
import .permission_rules;

fn digest(data: const u8[:]) -> u8[>..] {
    var output: u8[>..] = [];
    crypto::sha256_hex(data, output);
    return output;
}

fn read(run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> bool {
    let request = value::text(args, "file_path");
    var path: u8[>..] = [];
    if !run.host.office || !office::fields(args, " file_path node_path limit start_page page_count ") ||
        !tools::resolve_for(run, request, false, path) || path.len <= run.workspace.len ||
        permissions::read_denied(run.denies, run.workspace, path) { out.append("Office source not found"); return false; }
    let key = value::text(args, "node_path");
    let limit = value::number(args, "limit", 200);
    let relative = path[run.workspace.len + 1..];
    let ext = permissions::lowercase(relative);
    let kind = if ends_with(ext[..], ".docx") { "docx" } else if ends_with(ext[..], ".xlsx") { "xlsx" }
        else if ends_with(ext[..], ".pptx") { "pptx" } else { "" };
    if kind.len == 0 { out.append("PDF and image OCR require an admitted document host."); return false; }
    var data: u8[>..] = [];
    var content: u8[>..] = [];
    if !store::read_bounded(path, opc::MAX_FILE, data) || sync::cancel_token_is_canceled(run.cancel) ||
        !office::read(data, kind, key, limit, content) {
        out.append("Invalid or unsupported Office package, missing node or document exceeds limits.");
        return false;
    }
    let body = str("{\"kind\":\"", kind, "\",\"file_path\":", value::quoted(relative)[..], ",\"source_sha256\":\"",
        digest(data)[..], "\",\"capabilities\":{\"ooxml\":true,\"pdf_text\":false,\"pdf_page_image\":false,\"ocr\":false},", content[..], "}");
    if body.len > 65536 { out.append("Document response exceeds 64 KiB."); return false; }
    out.append(body[..]);
    return true;
}

fn build(kind: const u8[:], args: json::Node?, output: u8[>..]&) -> bool {
    if kind == "xlsx" && office::fields(args, " file_path kind sheets ") { return office::xlsx(json::member(args, "sheets"), output); }
    if kind == "pptx" && office::fields(args, " file_path kind slides ") { return office::pptx(json::member(args, "slides"), output); }
    if kind == "png" && office::fields(args, " file_path kind svg ") {
        var width = 0;
        var height = 0;
        return raster::render(value::text(args, "svg"), output, width, height) && width > 0 && height > 0;
    }
    if kind == "docx" && office::fields(args, " file_path kind blocks ") { return office::docx(json::member(args, "blocks"), output); }
    return false;
}

fn create(run: const agent::Run&, args: json::Node?, out: u8[>..]&, committed: u8[>..]&) -> bool {
    let request = value::text(args, "file_path");
    let kind = value::text(args, "kind");
    var path: u8[>..] = [];
    if !run.host.office || (kind.len != 4 && kind != "png") || !ends_with(permissions::lowercase(request)[..], str(".", kind)[..]) ||
        value::encode(args).len > 1048576 || !tools::resolve_for(run, request, false, path) || path.len <= run.workspace.len {
        out.append("Invalid Office kind, workspace path or input larger than 1 MiB.");
        return false;
    }
    let relative = path[run.workspace.len + 1..];
    let prior = stat_kind(path, false);
    let mode = stat_mode(path, false);
    var previous: u8[>..] = [];
    if prior != 0 && (prior != 1 || !store::read_bounded(path, opc::MAX_FILE, previous)) { out.append("Invalid Office destination"); return false; }
    var bytes: u8[>..] = [];
    var review: u8[>..] = [];
    if !build(kind, args, bytes) || (kind != "png" && !office::read(bytes, kind, "", 200, review)) { out.append("Office structure validation failed"); return false; }
    var checked: u8[>..] = [];
    var current: u8[>..] = [];
    if !tools::resolve_for(run, request, false, checked) || checked[..] != path[..] || stat_kind(path, false) != prior ||
        (prior == 1 && (!store::read_bounded(path, opc::MAX_FILE, current) || current[..] != previous[..])) ||
        sync::cancel_token_is_canceled(run.cancel) || !write_file_atomic(path, bytes) {
        out.append("Destination changed or publication failed"); return false;
    }
    var persisted: u8[>..] = [];
    if (prior == 1 && (mode < 0 || !chmod(path, mode & 511))) ||
        !store::read_bounded(path, opc::MAX_FILE, persisted) || persisted[..] != bytes[..] {
        out.append("Persisted bytes or permissions failed validation"); return false;
    }
    let hash = digest(persisted);
    format(committed, "sha256:", hash[..], relative);
    var end = min(review.len, 8000);
    while end > 0 && end < review.len && (review[end] & 192) == 128 { end--; }
    let display = value::quoted(relative);
    format(out, "{\"file_path\":", display[..], ",\"files\":[", display[..], "],\"kind\":\"", kind, "\",\"bytes\":", bytes.len,
        ",\"artifact_requested_path\":", value::quoted(request)[..], ",\"artifact_relative_path\":", display[..],
        ",\"artifact_content_digest\":\"", hash[..], "\",\"validated\":true,\"readback\":", value::quoted(review[..end])[..],
        ",\"readback_truncated\":", end < review.len, "}");
    return true;
}

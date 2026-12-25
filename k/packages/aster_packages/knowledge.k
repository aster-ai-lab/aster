namespace packages;
import std;
import json;
import aster_json;
import .identity;

const BINDING = "aster.code.package-session-binding.v1";
const LEASE = "agentic.ontology.r0-knowledge-lease-binding.v1";
const SNAPSHOT = "aster.use.capability-snapshot.v1";
const SEARCH = "aster.use.okf-knowledge-search-request.v1";
const READ = "aster.use.okf-knowledge-read-request.v1";
const CITATION = "aster.use.okf-knowledge-citation.v1";
const REQUEST = "aster.code.package-context-request.v1";
const RESPONSE = "aster.code.package-context-response.v1";

fn identity_tuple(node: json::Node?) -> u8[>..] {
    return str(value::quoted(value::text(node, "packageId"))[..], ",",
        value::quoted(value::text(node, "packageVersion"))[..], ",", value::number(node, "lifecycleGeneration"),
        ",", value::quoted(value::text(node, "generationDigest"))[..]);
}

fn snapshot_digest(node: json::Node?) -> u8[>..] {
    let knowledge = json::member(node, "knowledge");
    let body = str("[", identity_tuple(node)[..], ",", value::quoted(value::text(knowledge, "surfaceId"))[..], ",",
        value::quoted(value::text(knowledge, "formatVersion"))[..], ",",
        value::quoted(value::text(knowledge, "contentDigest"))[..], "]");
    return canonical(SNAPSHOT, body);
}

fn valid_lease(lease: json::Node?, generation: i64, digest: const u8[:]) -> bool {
    return value::fields(lease, " schema surfaceId formatVersion contentDigest searchSchema readSchema citationSchema lifecycleGeneration generationDigest ") &&
        value::text(lease, "schema") == LEASE && value::text(lease, "searchSchema") == SEARCH &&
        value::text(lease, "readSchema") == READ && value::text(lease, "citationSchema") == CITATION &&
        valid_id(value::text(lease, "surfaceId"), 256) && plain(value::text(lease, "formatVersion"), 64) &&
        valid_sha256(value::text(lease, "contentDigest")) && value::number(lease, "lifecycleGeneration") == generation &&
        value::text(lease, "generationDigest") == digest;
}

// Rust serializes the typed binding in declaration order when hashing a request.
fn binding(node: json::Node?) -> u8[>..] {
    let lease = json::member(node, "knowledge");
    let limits = json::member(node, "limits");
    let generation = value::number(node, "lifecycleGeneration");
    let digest = value::text(node, "generationDigest");
    let version = value::text(node, "packageVersion");
    let name = value::text(node, "packageId");
    let count = value::number(limits, "maxResults");
    let size = value::number(limits, "maxDocumentBytes");
    let total = value::number(limits, "maxTotalBytes");
    if !value::fields(node, " schema packageId packageVersion lifecycleGeneration generationDigest capabilitySnapshotDigest knowledge limits ") ||
       !value::fields(limits, " maxResults maxDocumentBytes maxTotalBytes ") ||
       value::text(node, "schema") != BINDING || !valid_package(name) || !plain(version, 128) ||
       generation < 1 || !valid_sha256(digest) || !valid_lease(lease, generation, digest) ||
       count < 1 || count > 4 || size < 1 || size > 6144 || total < 1 || total > 6144 { return str(""); }
    let capability = snapshot_digest(node);
    if value::text(node, "capabilitySnapshotDigest") != capability[..] { return str(""); }
    var encoded = str("{\"schema\":\"", BINDING, "\",\"packageId\":\"", name, "\",\"packageVersion\":", value::quoted(version)[..],
        ",\"lifecycleGeneration\":", generation, ",\"generationDigest\":\"", digest, "\",\"capabilitySnapshotDigest\":\"", capability[..], "\"");
    format(encoded, ",\"knowledge\":{\"schema\":\"", LEASE, "\",\"surfaceId\":\"", value::text(lease, "surfaceId"),
        "\",\"formatVersion\":", value::quoted(value::text(lease, "formatVersion"))[..],
        ",\"contentDigest\":\"", value::text(lease, "contentDigest"), "\",\"searchSchema\":\"", SEARCH,
        "\",\"readSchema\":\"", READ, "\",\"citationSchema\":\"", CITATION,
        "\",\"lifecycleGeneration\":", generation, ",\"generationDigest\":\"", digest, "\"}");
    format(encoded, ",\"limits\":{\"maxResults\":", count, ",\"maxDocumentBytes\":", size, ",\"maxTotalBytes\":", total, "}}");
    return encoded;
}

fn context_request(encoded: const u8[:], session: const u8[:], query: const u8[:], digest: u8[>..]&) -> u8[>..] {
    if encoded.len == 0 || digest.len != 0 || !valid_id(session, 256) || !plain(query, 4096, true) { return str(""); }
    let text = value::quoted(query);
    let body = str("[\"", REQUEST, "\",\"", session, "\",", text[..], ",", encoded, "]");
    digest.append(canonical(REQUEST, body));
    return str("{\"schema\":\"", REQUEST, "\",\"sessionId\":\"", session, "\",\"query\":", text[..],
        ",\"binding\":", encoded, ",\"requestDigest\":\"", digest[..], "\"}");
}

fn markdown(path: const u8[:]) -> bool {
    if !plain(path, 512, false, false) || !ends_with(path, ".md") || path[0] == '/' || contains(path, '\\') { return false; }
    for part in split(path, '/') { if part.len == 0 || part == "." || part == ".." { return false; } }
    return true;
}

fn citation_ok(data: json::Node?, node: json::Node?) -> bool {
    let identity = identity_tuple(node);
    let knowledge = json::member(node, "knowledge");
    let surface = value::text(data, "surfaceId");
    let digest = value::text(data, "contentDigest");
    let path = value::text(data, "documentPath");
    let title = value::text(data, "heading");
    let list = json::member(data, "evidenceIds");
    guard list else { return false; }
    if !value::fields(data, " schema packageId packageVersion lifecycleGeneration generationDigest surfaceId contentDigest documentPath heading evidenceIds citationDigest ") ||
        value::text(data, "schema") != CITATION || identity_tuple(data)[..] != identity[..] ||
        surface != value::text(knowledge, "surfaceId") || digest != value::text(knowledge, "contentDigest") ||
        !markdown(path) || !plain(title, 128) || !value::is_array(list) { return false; }
    var last: u8[..71] = "";
    var count = 0;
    json::each(list) { item =>
        let id, ok = json::as_string(item);
        if !ok || !valid_sha256(id) || compare(last[..], id) >= 0 || count >= 256 { return false; }
        last.clear();
        last.append(id);
        count++;
    }
    let body = str("[", identity[..], ",\"", surface, "\",\"", digest, "\",", value::quoted(path)[..], ",",
        value::quoted(title)[..], ",", value::encode(list)[..], "]");
    return count > 0 && value::text(data, "citationDigest") == canonical(CITATION, body)[..];
}

fn render_response(raw: const u8[:], expected: const u8[:], request_digest: const u8[:], out: u8[>..]&) -> bool {
    if expected.len == 0 || !valid_sha256(request_digest) { return false; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let response, err = json::parse(raw, nodes, bytes);
    if err.len > 0 || !value::fields(response, " schema requestDigest binding documents truncated ") ||
        value::text(response, "schema") != RESPONSE || value::text(response, "requestDigest") != request_digest { return false; }
    let _, typed = json::as_bool(json::member(response, "truncated"));
    let node = json::member(response, "binding");
    let docs = json::member(response, "documents");
    guard docs else { return false; }
    if !typed || !value::is_array(docs) || binding(node)[..] != expected { return false; }
    let limits = json::member(node, "limits");
    var total = 0;
    var count = 0;
    var seen: u8[>..] = [];
    var rendered: u8[>..] = [];
    json::each(docs) { document =>
        let citation = json::member(document, "citation");
        let id = value::text(citation, "citationDigest");
        let content = value::text(document, "content");
        count++;
        total += content.len;
        if !value::fields(document, " citation sourceDigest content byteCount ") ||
           count > value::number(limits, "maxResults") || total > value::number(limits, "maxTotalBytes") ||
           content.len == 0 || content.len > value::number(limits, "maxDocumentBytes") ||
           content.len != value::number(document, "byteCount") || sha256(content)[..] != value::text(document, "sourceDigest") ||
           !citation_ok(citation, node) || find(seen[..], id) >= 0 { return false; }
        seen.append(id);
        if count > 1 { rendered.append("\n\n"); }
        format(rendered, "[package citation=", id, " document=", value::text(citation, "documentPath"), " heading=",
            value::text(citation, "heading"), "]\n\n", content);
    }
    if count == 0 { return false; }
    out.append(rendered[..]);
    return true;
}

fn retained_binding(node: json::Node?, out: u8[>..]&) -> bool {
    guard node else { return false; }
    var present = false;
    json::each(node) { item =>
        if item.key == "package_binding" {
            if present { return false; }
            present = true;
            if value::encode(item)[..] != "null" {
                let encoded = binding(item);
                if encoded.len == 0 { return false; }
                out.append(encoded[..]);
            }
        }
    }
    return true;
}

fn history_matches(record: json::Node?) -> bool {
    var expected: u8[>..] = [];
    if !retained_binding(json::member(record, "snapshot"), expected) { return false; }
    let events = json::member(record, "events");
    guard events else { return true; }
    if !value::is_array(events) { return false; }
    json::each(events) { row =>
        let event = json::member(row, "event");
        if value::text(event, "type") == "package_context_bound" {
            let actual = binding(json::member(event, "binding"));
            if actual.len == 0 || (expected.len > 0 && actual[..] != expected[..]) { return false; }
            if expected.len == 0 { expected.append(actual[..]); }
        }
    }
    return true;
}

fn snapshot_matches(snapshot: json::Node?, injected: const u8[:]) -> bool {
    var expected: u8[>..] = [];
    if !retained_binding(json::member(snapshot, "session"), expected) || expected[..] != injected { return false; }
    let runs = json::member(snapshot, "run_records");
    guard runs else { return true; }
    if !value::is_array(runs) { return false; }
    json::each(runs) { record =>
        if !history_matches(record) { return false; }
    }
    return true;
}

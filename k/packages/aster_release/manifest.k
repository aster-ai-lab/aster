namespace release;
import std;
import fmt;
import math;
import os;
import json;
import aster_core;
import aster_packages;
import aster_json;
import .validation;

struct Section {
    kind: u8[..16] = "",
    label: u8[..128] = "",
    body: u8[..4608] = "",
    destination: u8[..256] = "",
    artifact: u8[..71] = "",
    level: i64 = 0,
}

root struct Manifest {
    protocol: u8[..48] = "",
    identity: u8[..71] = "",
    canonical: u8[>..] = [],
    sections: Section[>..] = [],
}

fn attributes(kind: const u8[:]) -> const u8[:] {
    if kind == "artifact" { return "digest media_type"; }
    if kind == "entrypoint" { return "args command"; }
    if kind == "health" { return "liveness_path port readiness_path shutdown_grace_seconds transport"; }
    if kind == "storage" { return "cache persistent_data workspace"; }
    if kind == "capability" { return "level"; }
    if kind == "secret" { return "destination target"; }
    if kind == "provenance" { return "digest uri"; }
    if kind == "inference" { return "credential_env_prefix endpoint_env_prefix"; }
    return "";
}

fn schema(kind: const u8[:], fields: json::Node?, section: Section&) -> bool {
    let keys = attributes(kind);
    if keys.len == 0 || !value::fields(fields, str(" ", keys, " ")) { return false; }
    if kind == "artifact" {
        let digest = value::text(fields, "digest");
        if !packages::valid_sha256(digest) || value::text(fields, "media_type") != IMAGE { return false; }
        section.artifact.append(digest);
        return true;
    }
    if kind == "entrypoint" {
        return value::text(fields, "command") == "/usr/bin/aster" &&
            value::encode(json::member(fields, "args"))[..] == """["code","harness","--manifest","/app/.aster/asset.acl"]""";
    }
    if kind == "health" {
        let port = value::number(fields, "port");
        let grace = value::number(fields, "shutdown_grace_seconds");
        let ready = value::text(fields, "readiness_path");
        let live = value::text(fields, "liveness_path");
        return value::text(fields, "transport") == "http" && port > 0 && port <= 65535 && grace > 0 && grace <= 3600 &&
            ready != live && portable_path(ready, false) && portable_path(live, false);
    }
    if kind == "storage" {
        let workspace = value::text(fields, "workspace");
        let cache = value::text(fields, "cache");
        let persistent = value::text(fields, "persistent_data");
        return (workspace == "read_only" || workspace == "ephemeral") &&
            (cache == "none" || cache == "ephemeral") && (persistent == "none" || persistent == "external");
    }
    if kind == "inference" {
        return environment(value::text(fields, "endpoint_env_prefix"), true) &&
            (!json::member(fields, "credential_env_prefix") || environment(value::text(fields, "credential_env_prefix"), true));
    }
    if kind == "capability" {
        let n = value::number(fields, "level");
        if n <= 0 || n > MAX_LEVEL { return false; }
        section.level = n;
        return true;
    }
    if kind == "secret" {
        let target = value::text(fields, "target");
        let destination = value::text(fields, "destination");
        if (target == "file" && portable_path(destination, true)) ||
           (target == "environment" && environment(destination)) {
            section.destination.append(destination);
            return true;
        }
        return false;
    }
    return kind == "provenance" && valid_uri(value::text(fields, "uri")) && packages::valid_sha256(value::text(fields, "digest"));
}

// ACL preserves unknown escape sequences and single quoted backslashes.
// JSON escapes such as \uXXXX must not change the admitted entrypoint.
fn decode(token: acl::Token, out: u8[>..]&) -> bool {
    if token.tag == 'w' { out.append(token.raw); return true; }
    if token.tag != 's' || token.raw.len < 2 || token.raw.len > MAX_TOKEN { return false; }
    let quote = token.raw[0];
    var i = 1;
    while i < token.raw.len - 1 {
        let c = token.raw[i];
        i++;
        if c == '\n' { return false; }
        if c != '\\' { out.push(c); continue; }
        if i >= token.raw.len - 1 { return false; }
        let escape = token.raw[i];
        i++;
        if escape == quote || (quote == '"' && escape == '\\') { out.push(escape); }
        else if quote == '"' && escape == 'n' { out.push('\n'); }
        else if quote == '"' && escape == 't' { out.push('\t'); }
        else if quote == '"' && escape == 'r' { out.push('\r'); }
        else { out.push('\\'); out.push(escape); }
    }
    return true;
}

fn argument_list(scan: acl::Scanner&, out: u8[>..]&) -> bool {
    out.push('[');
    var count: i64 = 0;
    loop {
        let token = acl::next(scan);
        if token.tag == ']' { out.push(']'); return count == 4; }
        if token.tag == ',' { continue; }
        if count >= 4 { return false; }
        var arg: u8[>..] = [];
        if token.tag != 's' || !decode(token, arg) { return false; }
        if count > 0 { out.push(','); }
        out.append(value::quoted(arg));
        count++;
    }
}

struct Attribute {
    key: u8[..32],
    first: i64,
    last: i64,
}

// ACL stores attributes by key. Reassignment keeps the last value.
// Labels are distinct declarations and must still be unique.
fn read_fields(scan: acl::Scanner&, result: u8[>..]&) -> bool {
    var out: u8[>..] = [];
    var fields: Attribute[>..] = [];
    loop {
        let key = acl::next(scan);
        if key.tag == '}' { break; }
        if key.raw.len > MAX_TOKEN || (key.tag != 'w' && key.tag != 's') ||
           !contains("=:", acl::next(scan).tag) { return false; }
        var name: u8[>..] = [];
        if !decode(key, name) || name.len == 0 || name.len > 32 { return false; }
        let first = out.len;
        let token = acl::next(scan);
        if token.raw.len > MAX_TOKEN { return false; }
        if token.tag == 's' {
            var data: u8[>..] = [];
            if !decode(token, data) { return false; }
            out.append(value::quoted(data));
        } else if token.tag == '[' {
            if !argument_list(scan, out) { return false; }
        } else if token.tag == 'w' {
            if !ascii::is_digit(token.raw[0]) { return false; }
            let number, ok = fmt::parse_f64(token.raw);
            if !ok || !(number >= 1.0 && number <= 65535.0) { return false; }
            if floor(number) != number { return false; }
            let integral = number as i64;
            format(out, integral);
        } else { return false; }
        var pos = fields.len;
        for field, i in fields {
            if field.key[..] == name[..] { pos = i; break; }
        }
        let attr = Attribute { key: name, first: first, last: out.len };
        if pos < fields.len { fields[pos] = attr; }
        else if pos == 5 { return false; }
        else { fields.push(attr); }
    }
    result.push('{');
    for field, i in fields {
        if i > 0 { result.push(','); }
        format(result, value::quoted(field.key)[..], ":", out[field.first..field.last]);
    }
    result.push('}');
    return true;
}

fn read_section(scan: acl::Scanner&, kind: const u8[:], section: Section&) -> bool {
    let keys = attributes(kind);
    if keys.len == 0 { return false; }
    section.kind.append(kind);
    if kind == "capability" || kind == "secret" || kind == "provenance" {
        let token = acl::next(scan);
        var name: u8[>..] = [];
        if token.tag != 's' || token.raw.len > MAX_TOKEN || !decode(token, name) || !dotted(name) { return false; }
        section.label.append(name);
    }
    if acl::next(scan).tag != '{' { return false; }
    var data: u8[>..] = [];
    if !read_fields(scan, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(data, nodes, decoded);
    if err.len > 0 || !schema(kind, record, section) { return false; }
    var canonical: u8[>..] = [];
    for key in split(keys, ' ') {
        let item = json::member(record, key);
        if item {
            if key == "args" {
                canonical.append("    args = [\"code\", \"harness\", \"--manifest\", \"/app/.aster/asset.acl\"]\n");
            } else {
                format(canonical, "    ", key, " = ", value::encode(item)[..], "\n");
            }
        } else if key != "credential_env_prefix" { return false; }
    }
    if canonical.len > section.body.cap { return false; }
    section.body.append(canonical);
    return true;
}

fn insert(doc: Manifest&, item: const Section&) -> bool {
    var first = doc.sections.len;
    for previous, i in doc.sections {
        if previous.kind[..] == item.kind[..] {
            if previous.label[..] == item.label[..] ||
                    (item.kind[..] == "secret" && previous.destination[..] == item.destination[..]) { return false; }
            if compare(item.label, previous.label) < 0 { first = min(first, i); }
        }
    }
    // Unordered groups occupy their original slots, even if another kind is interleaved.
    var carry = item;
    for i in first..doc.sections.len {
        if doc.sections[i].kind[..] == item.kind[..] {
            let next = doc.sections[i];
            doc.sections[i] = carry;
            carry = next;
        }
    }
    doc.sections.push(carry);
    return true;
}

fn has(doc: const Manifest&, kind: const u8[:], name: const u8[:] = "") -> bool {
    for item in doc.sections {
        if item.kind[..] == kind && (name.len == 0 || item.label[..] == name) { return true; }
    }
    return false;
}

fn emit(doc: const Manifest&, out: u8[>..]&) {
    format(out, "agent_release {\n  protocol = \"", doc.protocol[..], "\"\n  schema = \"", SCHEMA, "\"\n");
    for item in doc.sections {
        format(out, "  ", item.kind[..]);
        if item.label.len > 0 { format(out, " \"", item.label[..], "\""); }
        format(out, " {\n", item.body[..], "  }\n");
    }
    out.append("}\n");
}

fn parse(source: const u8[:], doc: Manifest&) -> bool {
    if source.len == 0 || source.len > MAX_SOURCE { return false; }
    var scan = acl::Scanner { source: source, .. };
    let root = acl::next(scan);
    if root.tag != 'w' || root.raw != "agent_release" || acl::next(scan).tag != '{' { return false; }
    var contract = false;
    loop {
        let token = acl::next(scan);
        if token.tag == '}' { break; }
        if (token.tag != 'w' && token.tag != 's') || token.raw.len > MAX_TOKEN { return false; }
        var key: u8[>..] = [];
        if !decode(token, key) { return false; }
        if key[..] == "protocol" || key[..] == "schema" {
            if !contains("=:", acl::next(scan).tag) { return false; }
            let input = acl::next(scan);
            var name: u8[>..] = [];
            if input.tag != 's' || input.raw.len > MAX_TOKEN || !decode(input, name) { return false; }
            if key[..] == "protocol" {
                doc.protocol.clear();
                if protocol_valid(name) { doc.protocol.append(name); }
            } else { contract = name[..] == SCHEMA; }
        } else {
            var item = Section { .. };
            if token.tag != 'w' || doc.sections.len >= MAX_ITEMS ||
                !read_section(scan, key, item) || !insert(doc, item) { return false; }
        }
    }
    if acl::next(scan).tag != 0 || !contract || doc.protocol.len == 0 ||
        !has(doc, "artifact") || !has(doc, "entrypoint") || !has(doc, "health") || !has(doc, "storage") ||
        !has(doc, "capability") || !has(doc, "provenance") ||
        (has(doc, "secret") && !has(doc, "capability", "secrets.external")) { return false; }
    return true;
}

fn reset(doc: Manifest&) {
    doc.identity.clear();
    doc.protocol.clear();
    doc.canonical.clear();
    doc.sections.clear();
}

fn admit(source: const u8[:], doc: Manifest&) -> bool {
    if source.len > MAX_SOURCE { reset(doc); return false; }
    let bytes = str(source);
    reset(doc);
    if !parse(bytes, doc) { reset(doc); return false; }
    var canonical: u8[>..] = [];
    emit(doc, canonical);
    doc.identity.append(packages::sha256(canonical));
    doc.canonical.append(canonical);
    return true;
}

struct Capability {
    name: u8[..128],
    level: i64,
}

fn verify_compatibility(doc: const Manifest&, protocol: const u8[:], offered: const Capability[:]) -> bool {
    if doc.identity.len != 71 || doc.protocol[..] != protocol || !protocol_valid(protocol) { return false; }
    var checked = Manifest { .. };
    if !admit(doc.canonical, checked) || checked.identity[..] != doc.identity[..] || checked.protocol[..] != protocol { return false; }
    for cap, i in offered {
        if !dotted(cap.name) || cap.level < 1 || cap.level > MAX_LEVEL { return false; }
        for previous in offered[..i] { if cap.name[..] == previous.name[..] { return false; } }
    }
    for item in checked.sections {
        if item.kind[..] != "capability" { continue; }
        var ok = false;
        for cap in offered {
            if cap.name[..] == item.label[..] && cap.level >= item.level { ok = true; break; }
        }
        if !ok { return false; }
    }
    return true;
}

fn verify(doc: const Manifest&) -> bool {
    let available = [Capability { name: "runtime.service", level: 1 },
                     Capability { name: "secrets.external", level: 1 },
                     Capability { name: "workspace.local", level: 1 }];
    return verify_compatibility(doc, PROTOCOL, available[..]);
}

struct Reference {
    kind: u8[..128],
    uri: u8[..2048],
    digest: u8[..71],
}

// The publication input replaces only matching provenance and the artifact digest.
// Re-admit both the template and the output. Never publish a partially bound manifest.
fn bind_publication(template: const Manifest&, digest: const u8[:], refs: const Reference[:], out: Manifest&) -> bool {
    reset(out);
    var checked = Manifest { .. };
    if !packages::valid_sha256(digest) || !admit(template.canonical, checked) ||
            checked.identity[..] != template.identity[..] { return false; }
    for ref, i in refs {
        if !dotted(ref.kind) || !valid_uri(ref.uri) || !packages::valid_sha256(ref.digest) { return false; }
        for other in refs[..i] { if ref.kind[..] == other.kind[..] { return false; } }
    }
    var matched: i64 = 0;
    for i in checked.sections.len {
        let item: Section& = checked.sections[i];
        if item.kind[..] == "artifact" {
            item.body.clear();
            format(item.body, "    digest = \"", digest, "\"\n    media_type = \"", IMAGE, "\"\n");
        } else if item.kind[..] == "provenance" {
            var found = false;
            for ref in refs {
                if ref.kind[..] == item.label[..] {
                    item.body.clear();
                    format(item.body, "    digest = \"", ref.digest[..], "\"\n    uri = ", value::quoted(ref.uri)[..], "\n");
                    matched++;
                    found = true;
                    break;
                }
            }
            if !found { return false; }
        }
    }
    var canonical: u8[>..] = [];
    emit(checked, canonical);
    return matched == refs.len && admit(canonical, out);
}

// Commands pin the image digest, not the digest of the ACL document.
fn artifact_digest(doc: const Manifest&) -> u8[>..] {
    var checked = Manifest { .. };
    if !admit(doc.canonical, checked) || doc.identity[..] != checked.identity[..] { return []; }
    for item in checked.sections {
        if item.kind[..] == "artifact" { return str(item.artifact[..]); }
    }
    return [];
}

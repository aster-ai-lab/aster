namespace packages;
import std;
import json;
import sync;
import uuid;
import aster_json;
import .identity;
import .provider;

const TASK_REQUEST = "aster.code.use-runtime-task-request.v1";
const TASK_RESULT = "aster.code.use-runtime-task-result.v1";
const TASK_PARAMS = """
{"type":"object","properties":{"argv":{"type":"array","description":"Arguments for the reviewed Runtime Task command, without shell interpretation.","items":{"type":"string","minLength":1,"maxLength":32768},"maxItems":256,"default":[]}},"additionalProperties":false}
""";

struct Projection {
    port: Endpoint,
    snapshot: u8[],
    name: u8[],
    definition: u8[],
    serialized: u8[],
    package_id: u8[],
    surface: u8[],
    generation: i64,
    timeout_ms: i64,
    json_output: bool,
}

fn task_name(name: const u8[:]) -> bool {
    if !starts_with(name, "use_tool_") || name.len > 128 { return false; }
    for c in name {
        if c != '_' && !ascii::is_digit(c) && (c < 'a' || c > 'z') { return false; }
    }
    return true;
}

fn identifier(part: const u8[:], surface: bool) -> bool {
    if part.len == 0 || part.len > (if surface { 64 } else { 128 }) ||
        !ascii::is_alnum(part[0]) || !ascii::is_alnum(part[part.len - 1]) ||
        (surface && ascii::is_digit(part[0])) { return false; }
    for c in part {
        if ascii::is_digit(c) || (c >= 'a' && c <= 'z') || c == '-' { continue; }
        if surface || (c != '_' && c != '.') { return false; }
    }
    return true;
}

fn machine(id: const u8[:]) -> bool {
    return valid_id(id, 256) && ascii::is_alnum(id[id.len - 1]);
}

fn scope_id(scope: json::Node?) -> bool {
    let kind = value::text(scope, "kind");
    let id = value::text(scope, "id");
    if !value::fields(scope, " kind id ") || (kind != "user" && kind != "workspace") || !machine(id) { return false; }
    for part in split(id, '/') { if part.len == 0 || part == "." || part == ".." { return false; } }
    return true;
}

fn project(port: const Endpoint&, snapshot: const u8[:], input: const u8[:], existing: Projection[>..]&) -> bool {
    if !connected(port) || !valid_sha256(snapshot) || input.len > 32768 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let spec, err = json::parse(input, nodes, decoded);
    if err.len > 0 || !value::fields(spec, " toolName surfaceId command jsonOutput timeoutMs scope lifecycleIdentity providerId ") ||
        !scope_id(json::member(spec, "scope")) || value::text(spec, "providerId") != port.name[..] || !machine(port.name) { return false; }
    let lifecycle = json::member(spec, "lifecycleIdentity");
    let name = value::text(spec, "toolName");
    let surface = value::text(spec, "surfaceId");
    let command = value::text(spec, "command");
    let json_output, typed = json::as_bool(json::member(spec, "jsonOutput"));
    let timeout = value::number(spec, "timeoutMs");
    let package_id = value::text(lifecycle, "packageId");
    let publisher, product, separated = split_once(package_id, '/');
    let generation = value::number(lifecycle, "generation");
    if !task_name(name) || !identifier(surface, true) || !plain(command, 256) || !typed || timeout < 1 || timeout > 3600000 ||
        !value::fields(lifecycle, " packageId packageDigest manifestDigest generation ") || !separated ||
        !identifier(publisher, false) || !identifier(product, false) || generation < 1 ||
        !valid_sha256(value::text(lifecycle, "packageDigest")) || !valid_sha256(value::text(lifecycle, "manifestDigest")) { return false; }
    for item in existing {
        if item.name == name || item.snapshot != snapshot { return false; }
    }
    let description = str("Run the reviewed Aster Use Runtime Task '", package_id, ":", surface,
        "' (", command, ") through its exact package generation. Arguments are passed as bounded argv without shell interpretation.");
    let offer = str("{\"name\":\"", name, "\",\"description\":", value::quoted(description)[..],
        ",\"parameters\":", trim(TASK_PARAMS), "}");
    let serialized = value::encode(spec);
    existing.push(Projection { port: port, snapshot: snapshot, name: name, definition: offer[..], serialized: serialized[..],
        package_id: package_id, surface: surface, generation: generation, timeout_ms: timeout, json_output: json_output });
    return true;
}

fn argv(args: json::Node?) -> u8[>..] {
    if !value::fields(args, " argv ") { return str(""); }
    let list = json::member(args, "argv");
    guard list else { return str("[]"); }
    if !value::is_array(list) { return str(""); }
    var count = 0;
    json::each(list) { item =>
        let text, ok = json::as_string(item);
        if !ok || text.len == 0 || text.len > 32768 || contains(text, 0) || count >= 256 { return str(""); }
        count++;
    }
    return value::encode(list);
}

fn task_request(projection: const Projection&, args: json::Node?) -> u8[>..] {
    let arguments = argv(args);
    if arguments.len == 0 { return str(""); }
    var invocation: u8[>..] = [];
    var request: u8[>..] = [];
    uuid::format(uuid::v4(), invocation);
    uuid::format(uuid::v4(), request);
    return str("{\"schema\":\"", TASK_REQUEST, "\",\"projection\":", projection.serialized,
        ",\"invocationId\":\"code-use-", invocation[..], "-invocation\",\"requestId\":\"code-use-", request[..],
        "-request\",\"argv\":", arguments[..], ",\"deadlineAtMs\":", time_ns() / 1000000 + projection.timeout_ms, "}");
}

fn task_output(spec: const Projection&, raw: const u8[:], result: u8[>..]&, receipt: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let execution, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !value::fields(execution, " schema packageId surfaceId lifecycleGeneration providerId exitCode stdout stderr truncated ") ||
        value::text(execution, "schema") != TASK_RESULT || value::text(execution, "packageId") != spec.package_id ||
        value::text(execution, "surfaceId") != spec.surface || value::number(execution, "lifecycleGeneration") != spec.generation ||
        value::text(execution, "providerId") != spec.port.name[..] || value::number(execution, "exitCode", -1) != 0 { return false; }
    let text, valid = json::as_string(json::member(execution, "stdout"));
    let errors, diagnostic = json::as_string(json::member(execution, "stderr"));
    let truncated, typed = json::as_bool(json::member(execution, "truncated"));
    if !typed || !valid || !diagnostic || text.len > 16777216 || errors.len > 16777216 { return false; }
    if spec.json_output {
        var checked: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let _, issue = json::parse(text, checked, decoded);
        if issue.len > 0 { return false; }
    }
    let output = if spec.json_output { str(text) } else { value::quoted(text) };
    format(result, "{\"exitCode\":0,\"output\":", output[..], ",\"stderr\":", value::quoted(errors)[..],
        ",\"truncated\":", truncated, "}");
    format(receipt, "{\"schema\":\"", TASK_RESULT, "\",\"capabilitySnapshotDigest\":\"", spec.snapshot,
        "\",\"packageId\":\"", spec.package_id, "\",\"surfaceId\":\"", spec.surface,
        "\",\"lifecycleGeneration\":", spec.generation, ",\"providerId\":\"", spec.port.name[..], "\"}");
    return true;
}

fn dispatch_task(spec: const Projection&, session: const u8[:], args: json::Node?, token: sync::CancelToken,
                 result: u8[>..]&, receipt: u8[>..]&) -> bool {
    let payload = task_request(spec, args);
    var raw: u8[>..] = [];
    if !invoke(spec.port, RUNTIME_TASK, session, spec.name, payload, spec.timeout_ms, token, raw) ||
       sync::cancel_token_is_canceled(token) || !task_output(spec, raw, result, receipt) {
        result.append("Runtime Task failed or returned a response for another projection.");
        return false;
    }
    return true;
}

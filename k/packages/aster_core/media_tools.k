// Map a single advertised MCP media schema to the two terminal commands.
// Never guess a destination if multiple servers advertise the same name.
namespace media_tools;
import std;
import json;
import http.client;
import .value;

struct Binding {
    name: u8[..128] = "",
    description: u8[..16] = "",
    image: u8[..32] = "",
}

fn string_field(properties: json::Node?, name: const u8[:]) -> bool {
    let field = json::member(properties, name);
    return value::text(field, "type") == "string";
}

fn resolve(remote: const u8[:], video: bool, binding: Binding&) -> bool {
    let raw = str("[", remote, "]");
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, issue = json::parse(raw, nodes, bytes);
    guard list else { return false; }
    if issue.len > 0 || !value::is_array(list) { return false; }
    let suffix = if video { "__image_to_video" } else { "__image_gen" };
    json::each(list) { item =>
        let name = value::text(item, "name");
        if starts_with(name, "mcp__") && ends_with(name, suffix) {
            if name.len > binding.name.cap || name.len <= suffix.len + 5 || binding.name.len != 0 { return false; }
            let schema = json::member(item, "parameters");
            let properties = json::member(schema, "properties");
            if value::text(schema, "type") != "object" || !value::is_object(properties) { return false; }
            for key in ["prompt", "description"] {
                if string_field(properties, key) { binding.description.append(key); break; }
            }
            if binding.description.len == 0 { return false; }
            if video {
                for key in ["image_url", "source_image_url", "image"] {
                    if string_field(properties, key) { binding.image.append(key); break; }
                }
            }
            let required = json::member(schema, "required");
            if required {
                if !value::is_array(required) { return false; }
                json::each(required) { entry =>
                    let key, ok = json::as_string(entry);
                    if !ok || key.len == 0 || (key != binding.description[..] && key != binding.image[..]) { return false; }
                }
            }
            binding.name.append(name);
        }
    }
    return binding.name.len > 0;
}

fn arguments(binding: const Binding&, text: const u8[:], image: const u8[:]) -> u8[>..] {
    var raw = str("{\"", binding.description[..], "\":", value::quoted(text)[..]);
    if binding.image.len > 0 && image.len > 0 {
        format(raw, ",\"", binding.image[..], "\":", value::quoted(image)[..]);
    }
    raw.push('}');
    return raw;
}

fn web_link(url: const u8[:]) -> bool {
    if url.len < 9 || url.len > 4096 || !starts_with(url, "https://") { return false; }
    for c in url { if c <= 32 || c >= 127 || contains("\"<>\\", c) { return false; } }
    let host, _, _ = split_once(url[8..], '/');
    if host.len == 0 || contains(host, '@') { return false; }
    var parsed = http::ParsedUrl { .. };
    return http::parse_url(url, parsed) && parsed.is_https && parsed.host.len > 0;
}

fn result(raw: const u8[:], video: bool) -> u8[>..] {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let reply, issue = json::parse(raw, nodes, bytes);
    if issue.len > 0 || !value::is_object(reply) || value::flag(reply, "isError") { return []; }
    let structured = json::member(reply, "structuredContent");
    for key in [if video { "video_url" } else { "image_url" }, "url", "output_url"] {
        let link = value::text(structured, key);
        if web_link(link) { return str(link); }
    }
    let content = json::member(reply, "content");
    if content && value::is_array(content) {
        json::each(content) { part =>
            if value::text(part, "type") == "text" {
                let link = trim(value::text(part, "text"));
                if web_link(link) { return str(link); }
            } else if value::text(part, "type") == "resource_link" {
                let link = value::text(part, "uri");
                if web_link(link) { return str(link); }
            }
        }
    }
    return [];
}

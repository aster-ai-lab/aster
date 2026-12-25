// Report field positions relative to the unmodified params object, including
// escaped keys and whitespace. Only malformed requests need this second scan.
namespace request;
import std;
import json;
import aster_core;

fn bounds(raw: const u8[:], object: json::Node?, key: const u8[:]) -> i64, i64 {
    guard object else { return 0, 0; }
    var reader = json::reader(raw);
    var field = object.first;
    var start = 0;
    var end = 0;
    json::each_member(reader) { _ =>
        json::peek(reader);
        let at = reader.pos;
        json::skip(reader);
        if field {
            if end == 0 && field.key == key { start = at; end = reader.pos; }
            field .= field.next;
        }
    }
    return start, end;
}

fn type_label(v: json::Node&) -> u8[>..] {
    match v.val {
        Bool x => { return str("boolean \x60", x.v, "\x60"); },
        Int x => { return str("integer \x60", x.v, "\x60"); },
        Num x => { return str("floating point \x60", x.v, "\x60"); },
        Null => { return str("null"); },
        Arr => { return str("sequence"); },
        Obj => { return str("map"); },
        Str => { return str("string"); },
    }
}

fn shape(method: const u8[:]) -> const u8[:] {
    if method == "authenticate" { return "methodId"; }
    if method == "session/new" { return "cwd mcpServers"; }
    if method == "session/load" { return "mcpServers cwd sessionId"; }
    if method == "session/fork" || method == "session/resume" { return "sessionId cwd"; }
    if method == "session/prompt" { return "sessionId prompt"; }
    if method == "session/set_model" { return "sessionId modelId"; }
    if method == "session/set_mode" { return "sessionId modeId"; }
    if method == "session/set_config_option" { return "sessionId configId"; }
    if method == "_aster/session/prompt_status/v1" { return "sessionId promptId"; }
    return "";
}

fn validate(root: json::Node?, line: const u8[:], method: const u8[:], params: json::Node?, error: u8[>..]&) -> bool {
    let fields = shape(method);
    if fields.len == 0 { return true; }
    if !value::is_object(params) { return false; }
    for key in split(fields, ' ') {
        let field = json::member(params, key);
        if !field {
            let start, end = bounds(line, root, "params");
            format(error, "missing field \x60", key, "\x60 at line 1 column ", end - start);
            return false;
        }
        let array = key == "mcpServers" || key == "prompt";
        let _, text = json::as_string(field);
        if (array && value::is_array(field)) || (!array && text) { continue; }
        let begin, end = bounds(line, root, "params");
        let at, column = bounds(line[begin..end], params, key);
        let index = if value::is_object(field) || value::is_array(field) { at + 1 } else { column };
        format(error, "invalid type: ", type_label(field)[..], ", expected ",
               if array { "a sequence" } else { "a string" }, " at line 1 column ", index);
        return false;
    }
    return true;
}

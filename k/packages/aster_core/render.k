namespace render;
import std;
import json;
import .value;
import .catalog;
import .executor;
import text.unicode;

// ACP content is a bounded UI preview. rawOutput and model context have
// their own budgets and may include the long-output artifact URI.
fn preview(name: const u8[:], text: const u8[:]) -> const u8[:] {
    if text.len <= 4000 { return text; }
    var scalars = 0;
    var pos = 0;
    var line = 0;
    while pos < text.len && scalars < 4000 {
        if text[pos] == '\n' { line = pos; }
        scalars++;
        pos++;
        while pos < text.len && unicode::is_cont(text[pos]) { pos++; }
    }
    if pos < text.len && line > 0 && (name == "read" || name == "office_read") { return text[..line]; }
    return text[..pos];
}

fn raw(name: const u8[:], args: const u8[:], ok: bool, code: i64, output: const u8[:]) -> u8[>..] {
    if name == "bash" {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let input, err = json::parse(args, nodes, strings);
        let command = if err.len == 0 { value::text(input, "command") } else { "" };
        let content = value::quoted(output);
        return str(",\"rawOutput\":{\"type\":\"Bash\",\"command\":", value::quoted(command)[..],
            ",\"output\":", content[..], ",\"output_for_prompt\":", content[..], ",\"exit_code\":", code,
            ",\"total_bytes\":", output.len, ",\"discarded_bytes\":0,\"signal\":null,\"description\":null,\"current_dir\":\"\",\"output_file\":\"\",\"truncated\":false,\"timed_out\":",
            code < 0 && output == "Command cancelled or timed out", "}");
    }
    if ok && name == "office_file" {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let result, err = json::parse(output, nodes, buf);
        if err.len > 0 || !value::flag(result, "validated") { return str(""); }
        var data = str(",\"rawOutput\":{");
        for key, i in ["artifact_relative_path", "artifact_requested_path", "artifact_content_digest", "file_path", "files", "kind", "bytes", "validated"] {
            if i > 0 { data.push(','); }
            json::format_key(data, key);
            value::write(data, json::member(result, key));
        }
        data.push('}');
        return data;
    }
    if !ok || tools::kind(name) == "search" { return str(",\"rawOutput\":", value::quoted(output)[..]); }
    return str("");
}

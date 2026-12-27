// Plugin preferences share the CLI's user TOML and config-init lock.
namespace pluginprefs;
import std;
import toml;
import text.unicode;

const LIMIT = 1048576;

// The standard library reads ordinary tables. Number each source in an
// in-memory projection so unrelated plugin preferences remain addressable.
fn parse(source: const u8[:], doc: toml::Doc&) -> i64 {
    if source.len > LIMIT || !unicode::valid_utf8(source) { return -1; }
    if find(source, "[[") < 0 { return if toml::parse(source, doc) { 0 } else { -1 }; }
    var count = 0;
    var normalized: u8[>..] = [];
    for line in split(source, '\n') {
        let row = trim(line);
        if !starts_with(row, "[[") { format(normalized, line, "\n"); continue; }
        var key: u8[>..] = [];
        var at = 2;
        if !toml::parse_key_path(row, at, key) || key[..] != "marketplace.sources" ||
           !starts_with(row[at..], "]]") { return -1; }
        let tail = trim(row[at+2..]);
        if tail.len > 0 && tail[0] != '#' { return -1; }
        format(normalized, "[marketplace.sources.", count, "]\n");
        count++;
    }
    return if toml::parse(normalized, doc) { count } else { -1 };
}

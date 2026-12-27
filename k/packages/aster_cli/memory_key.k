namespace memorycmd;
import std;
import path;
import hex;
import crypto.blake3;

fn repository(url: const u8[:]) -> const u8[:] {
    let colon = find(url, ":");
    if colon < 0 { return ""; }
    var start = colon + 1;
    if !contains(url[..colon], '@') || contains(url[..colon], '/') {
        let scheme = find(url, "//");
        if scheme < 0 { return ""; }
        let slash = find(url[scheme+2..], "/");
        if slash < 0 { return ""; }
        start = scheme + 3 + slash;
    }
    var end = url.len;
    while end >= start + 4 && url[end-4..end] == ".git" { end -= 4; }
    while end > start && url[end-1] == '/' { end--; }
    while start < end && url[start] == '/' { start++; }
    if !contains(url[start..end], '/') { return ""; }
    return url[start..end];
}

// Memory uses the normalized origin when present, and only the first four
// digest bytes. Session history uses a separate, path-based identifier.
fn workspace_key(directory: const u8[:], origin: const u8[:]) -> u8[>..] {
    let repo = repository(origin);
    let input = if repo.len > 0 { repo } else { directory };
    let label = path::base(input);
    var slug: u8[>..] = [];
    for c in label {
        if ascii::is_alnum(c) { slug.push(c); }
        else if slug.len == 0 || slug[slug.len-1] != '-' { slug.push('-'); }
        if slug.len == 40 { break; }
    }
    to_lower(slug[..]);
    var key: u8[>..] = [];
    let start = if slug.len > 0 && slug[0] == '-' { 1 } else { 0 };
    let end = if slug.len > 0 && slug[slug.len-1] == '-' { slug.len - 1 } else { slug.len };
    if end > start { key.append(slug[start..end]); }
    else { key.append("workspace"); }
    key.push('-');
    let digest = blake3::sum256(input);
    hex::encode(key, digest[..4]);
    return key;
}

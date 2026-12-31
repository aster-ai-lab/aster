namespace toolversion;
import std;

struct Candidate { id: u8[..255] = "", prerelease: bool = false }

fn digit(c: u8) -> bool { return c >= '0' && c <= '9'; }

fn plain(v: const u8[:]) -> const u8[:] {
    if v.len > 1 && (v[0] == 'v' || v[0] == 'V') && digit(v[1]) { return v[1..]; }
    return v;
}

fn prerelease(v: const u8[:]) -> bool {
    let id = plain(v);
    let dash = find(id, "-");
    if dash < 5 || dash + 1 == id.len { return false; }
    var fields = 0;
    for field in split(id[..dash], '.') {
        if field.len == 0 || (field.len > 1 && field[0] == '0') { return false; }
        for c in field { if !digit(c) { return false; } }
        fields++;
    }
    return fields == 3;
}

fn char_rank(c: u8) -> i64 {
    return if c == '-' { -1 } else { (c as i64) + 1 };
}

// Numeric runs are compared without truncating them to machine integers.
fn order(a: const u8[:], b: const u8[:]) -> i64 {
    let left = plain(a);
    let right = plain(b);
    var i = 0;
    var j = 0;
    while i < left.len && j < right.len {
        if digit(left[i]) && digit(right[j]) {
            var x = i;
            var y = j;
            while i < left.len && digit(left[i]) { i++; }
            while j < right.len && digit(right[j]) { j++; }
            while x + 1 < i && left[x] == '0' { x++; }
            while y + 1 < j && right[y] == '0' { y++; }
            if i-x != j-y { return (i-x) - (j-y); }
            let diff = compare(left[x..i], right[y..j]);
            if diff != 0 { return diff; }
        } else {
            if left[i] != right[j] { return char_rank(left[i]) - char_rank(right[j]); }
            i++;
            j++;
        }
    }
    if i == left.len && j == right.len { return compare(a, b); }
    if i < left.len { return if left[i] == '-' { -1 } else { 1 }; }
    return if right[j] == '-' { 1 } else { -1 };
}

fn matches(query: const u8[:], version: const u8[:]) -> bool {
    if query.len == 0 { return false; }
    let q = plain(query);
    let v = plain(version);
    if q.len == 0 || !starts_with(v, q) { return false; }
    if v.len == q.len || ends_with(q, "-") { return true; }
    return v.len > q.len + 1 && (v[q.len] == '-' || v[q.len] == '.' || (v[q.len] == '+' && digit(q[0])));
}

fn subtract(version: const u8[:], amount: const u8[:]) -> u8[>..] {
    var parts: u64[>..] = [];
    for field in split(plain(version), '.') {
        let number, valid = parse_uint(field);
        if !valid || number > 4294967295 { return str(""); }
        parts.push(number);
    }
    var keep = 0;
    for field in split(amount, '.') {
        if keep >= parts.len { break; }
        let number, valid = parse_uint(field);
        if !valid || number > 4294967295 { return str(""); }
        if number > parts[keep] {
            while keep > 0 && parts[keep-1] == 0 { keep--; }
            if keep == 0 { return str("0"); }
            parts[keep-1]--;
            break;
        }
        parts[keep] -= number;
        keep++;
    }
    var out: u8[>..] = [];
    for i in keep {
        if i > 0 { out.push('.'); }
        format(out, parts[i]);
    }
    return out;
}

recursive fn select(versions: const Candidate[:], raw: const u8[:], depth: i64 = 0) -> i64 {
    if depth > 16 || raw.len == 0 { return -1; }
    if starts_with(raw, "sub-") {
        let colon = find(raw, ":");
        if colon < 5 { return -1; }
        let index = select(versions, raw[colon+1..], depth + 1);
        if index < 0 { return -1; }
        let adjusted = subtract(versions[index].id, raw[4..colon]);
        return select_version(versions, adjusted);
    }
    return select_version(versions, raw);
}

fn select_version(versions: const Candidate[:], raw: const u8[:]) -> i64 {
    let prefix = starts_with(raw, "prefix:");
    let query = if prefix { raw[7..] } else { raw };
    var lower = str(query);
    to_lower(lower[..]);
    let latest = lower[..] == "latest";
    var best = -1;
    var fallback = -1;
    for row, i in versions {
        let id = row.id[..];
        if !prefix && !latest && id == query { return i; }
        if !latest && !matches(query, id) { continue; }
        if row.prerelease && id != query {
            if latest && (fallback < 0 || order(id, versions[fallback].id) > 0) { fallback = i; }
            continue;
        }
        if best < 0 || order(id, versions[best].id) > 0 { best = i; }
    }
    return if best >= 0 { best } else { fallback };
}

struct Alias { key: u8[..255] = "", target: u8[..1024] = "" }

recursive fn effective(listing: const Candidate[:], aliases: const Alias[:], request: const u8[:], out: u8[>..]&, depth: i64 = 0) -> bool {
    if depth > 32 || request.len == 0 { return false; }
    for alias in aliases {
        if alias.key[..] == request { return effective(listing, aliases, alias.target, out, depth+1); }
    }
    if starts_with(request, "sub-") {
        let colon = find(request, ":");
        if colon < 5 || !effective(listing, aliases, request[colon+1..], out, depth+1) { return false; }
        let index = select_version(listing, out);
        if index < 0 { return false; }
        out.clear();
        out.append(subtract(listing[index].id, request[4..colon])[..]);
        return out.len > 0;
    }
    if contains(request, ':') && !starts_with(request, "prefix:") { return false; }
    out.append(request);
    return true;
}

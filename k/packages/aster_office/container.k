// Bounded in-memory OPC package. Decode ZIP stored and deflated parts into
// memory only. Never visit external relationships or extract host paths.
namespace opc;
import std;
import archive.zip;
import hash;
import compress.gzip;
import text.unicode;

const MAX_FILE = 20971520;
const MAX_INFLATED = 67108864;
const MAX_PARTS = 4096;
const XML = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>";
const SCHEMA = "http://schemas.openxmlformats.org/";
const R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
const REL = "http://schemas.openxmlformats.org/package/2006/relationships";

struct Part {
    key: i64,
    length: i64,
    offset: i64,
    size: i64,
}

root struct Book {
    names: u8[>..] = [],
    buffer: u8[>..] = [],
    parts: Part[>..] = [],
}

fn name(book: const Book&, i: i64) -> const u8[:] {
    let item = book.parts[i];
    return book.names[item.key..item.key + item.length];
}

fn index(book: const Book&, key: const u8[:]) -> i64 {
    for _, i in book.parts {
        if name(book, i) == key { return i; }
    }
    return -1;
}

fn read(book: const Book&, key: const u8[:]) -> const u8[:] {
    let i = index(book, key);
    if i < 0 { return ""; }
    let item = book.parts[i];
    return book.buffer[item.offset..item.offset + item.size];
}

fn inflate(src: const u8[:], crc: u32, size: i64, out: u8[>..]&) -> bool {
    // The K runtime checks a single gzip member, including its CRC and size.
    // Supply only the RFC 1952 framing around the raw DEFLATE bitstream.
    var member: u8[>..] = [];
    let header: u8[10] = [31, 139, 8, 0, 0, 0, 0, 0, 0, 255];
    member.append(header[..]);
    member.append(src);
    zip::put_u32_le(member, crc);
    zip::put_u32_le(member, size as u32);
    return gzip::decompress(member, max(1, size), out) == size;
}

fn open(raw: const u8[:], book: Book&) -> bool {
    if !open_archive(raw, book, MAX_FILE, MAX_INFLATED) { return false; }
    for _, i in book.parts {
        let key = name(book, i);
        if ends_with(key, ".xml") || ends_with(key, ".rels") {
            let xml = read(book, key);
            if !unicode::valid_utf8(xml) || contains(xml, 0) || find(xml, "<!DOCTYPE") >= 0 || find(xml, "<!ENTITY") >= 0 { return false; }
        }
    }
    return index(book, "[Content_Types].xml") >= 0 && index(book, "_rels/.rels") >= 0;
}

// Decode ordinary ZIP members without applying Office-specific XML rules.
fn open_archive(raw: const u8[:], book: Book&, max_file: i64, max_inflated: i64) -> bool {
    if raw.len < 22 || raw.len > max_file || book.parts.len > 0 { return false; }
    var trailer = raw.len - 22;
    let start = max(0, trailer - 65535);
    while trailer >= start {
        if zip::read_u32_le(raw, trailer) == zip::SIG_EOCD &&
            trailer + 22 + zip::read_u16_le(raw, trailer + 20) == raw.len { break; }
        trailer--;
    }
    if trailer < start || zip::read_u32_le(raw, trailer + 4) != 0 { return false; }
    let count: i64 = zip::read_u16_le(raw, trailer + 10);
    let offset: i64 = zip::read_u32_le(raw, trailer + 16);
    if count == 0 || count > MAX_PARTS || zip::read_u16_le(raw, trailer + 8) != count ||
        offset + zip::read_u32_le(raw, trailer + 12) != trailer { return false; }
    var cursor = offset;
    for _ in count {
        if cursor + 46 > trailer || zip::read_u32_le(raw, cursor) != zip::SIG_CD { return false; }
        let flags = zip::read_u16_le(raw, cursor + 8);
        let method = zip::read_u16_le(raw, cursor + 10);
        let crc = zip::read_u32_le(raw, cursor + 16);
        let packed: i64 = zip::read_u32_le(raw, cursor + 20);
        let size: i64 = zip::read_u32_le(raw, cursor + 24);
        let len: i64 = zip::read_u16_le(raw, cursor + 28);
        let local: i64 = zip::read_u32_le(raw, cursor + 42);
        let end = cursor + 46 + len + zip::read_u16_le(raw, cursor + 30) + zip::read_u16_le(raw, cursor + 32);
        if (flags & 65) != 0 || (method != 0 && method != 8) || (method == 0 && size != packed) || len == 0 || len > 1024 ||
           end > trailer || local + 30 > offset || zip::read_u32_le(raw, local) != zip::SIG_LOCAL ||
           zip::read_u16_le(raw, local + 6) != flags || zip::read_u16_le(raw, local + 8) != method ||
           zip::read_u16_le(raw, local + 26) != len || size + book.buffer.len > max_inflated { return false; }
        if (flags & 8) == 0 && (zip::read_u32_le(raw, local + 14) != crc ||
            zip::read_u32_le(raw, local + 18) != packed || zip::read_u32_le(raw, local + 22) != size) { return false; }
        let pos = local + 30 + len + zip::read_u16_le(raw, local + 28);
        let key = raw[cursor + 46..cursor + 46 + len];
        if pos + packed > offset || key != raw[local + 30..local + 30 + len] || !zip::is_safe_path(key) ||
           !unicode::valid_utf8(key) || index(book, key) >= 0 || contains(key, 0) { return false; }
        let at = book.buffer.len;
        let bytes = raw[pos..pos + packed];
        if method == 0 { book.buffer.append(bytes); }
        else if !inflate(bytes, crc, size, book.buffer) { return false; }
        if book.buffer.len != at + size || hash::crc32(book.buffer[at..]) != crc { return false; }
        book.parts.push(Part { key: book.names.len, length: len, offset: at, size: size });
        book.names.append(key);
        cursor = end;
    }
    return cursor == trailer;
}

fn add(pack: zip::Writer&, name: const u8[:], data: const u8[:]) -> bool {
    return data.len > 0 && pack.buf.len + data.len + name.len + 30 <= MAX_FILE && zip::writer_add_stored(pack, name, data);
}

fn override(key: const u8[:], kind: const u8[:]) -> u8[>..] {
    return str("<Override PartName=\"/", key, "\" ContentType=\"application/vnd.openxmlformats-officedocument.", kind, "+xml\"/>");
}

fn relation(id: i64, kind: const u8[:], target: const u8[:]) -> u8[>..] {
    return str("<Relationship Id=\"rId", id, "\" Type=\"", R, "/", kind, "\" Target=\"", target, "\"/>");
}

fn relations(list: const u8[:]) -> u8[>..] {
    return str(XML, "<Relationships xmlns=\"", REL, "\">", list, "</Relationships>");
}

fn finalize(pack: zip::Writer&, target: const u8[:], types: const u8[:], output: u8[>..]&) -> bool {
    let manifest = str(XML, "<Types xmlns=\"", SCHEMA, "package/2006/content-types\">",
        "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>",
        "<Default Extension=\"xml\" ContentType=\"application/xml\"/>",
        "<Default Extension=\"png\" ContentType=\"image/png\"/>", types, "</Types>");
    if !add(pack, "[Content_Types].xml", manifest) || !add(pack, "_rels/.rels", relations(relation(1, "officeDocument", target))) { return false; }
    zip::writer_finish(pack, output);
    return output.len <= MAX_FILE;
}

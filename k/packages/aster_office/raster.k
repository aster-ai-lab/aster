// Deterministic rasterizer for the static SVG chart primitives accepted by
// office_file. No fonts, URI references, CSS, foreign content or I/O.
namespace raster;
import std;
import math;
import fmt;
import encoding.xml;
import compress.gzip;
import hash;
import .markup;
import .view_base;

struct Color {
    r: i64 = 0,
    g: i64 = 0,
    b: i64 = 0,
    active: bool = true,
}

struct Brush {
    fill: Color = Color { .. },
    stroke: Color = Color { active: false, .. },
    thickness: f64 = 1.0,
    opacity: f64 = 1.0,
}

struct Point { x: f64, y: f64 }

root struct Image {
    width: i64 = 0,
    height: i64 = 0,
    x: f64 = 0.0,
    y: f64 = 0.0,
    scale: f64 = 1.0,
    budget: i64 = 100000000,
    pixels: u8[>..] = [],
}

fn put_word(out: u8[>..]&, n: u32) {
    out.push((n >> 24) as! u8);
    out.push(((n >> 16) & 255) as! u8);
    out.push(((n >> 8) & 255) as! u8);
    out.push((n & 255) as! u8);
}

fn chunk(out: u8[>..]&, name: const u8[:], bytes: const u8[:]) {
    put_word(out, bytes.len as u32);
    let first = out.len;
    out.append(name);
    out.append(bytes);
    let crc = hash::crc32(out[first..]);
    put_word(out, crc);
}

fn png(image: const Image&, out: u8[>..]&) -> bool {
    var compressed: u8[>..] = [];
    if image.width < 1 || image.height < 1 || !gzip::compress(image.pixels, 6, compressed) ||
        compressed.len < 18 || compressed[2] != 8 || compressed[3] != 0 { return false; }
    let marker: u8[8] = [137, 80, 78, 71, 13, 10, 26, 10];
    var header: u8[>..] = [];
    put_word(header, image.width as u32);
    put_word(header, image.height as u32);
    let flags: u8[5] = [8, 6, 0, 0, 0];
    header.append(flags[..]);
    var a: u32 = 1;
    var b: u32 = 0;
    for v in image.pixels { a = (a + v) % 65521; b = (b + a) % 65521; }
    var payload: u8[>..] = [120, 156];
    payload.append(compressed[10..compressed.len - 8]);
    put_word(payload, (b << 16) | a);
    out.append(marker[..]);
    chunk(out, "IHDR", header);
    chunk(out, "IDAT", payload);
    chunk(out, "IEND", "");
    return out.len <= 20971520;
}

fn colour(value: const u8[:], ink: Color&) -> bool {
    if value.len == 0 { return true; }
    if value == "none" || value == "transparent" { ink.active = false; return true; }
    var code = -1;
    if value[0] == '#' && (value.len == 4 || value.len == 7) {
        code = 0;
        for digit in value[1..] {
            var x = -1;
            if digit >= '0' && digit <= '9' { x = digit - '0'; }
            else if digit >= 'a' && digit <= 'f' { x = digit - 'a' + 10; }
            else if digit >= 'A' && digit <= 'F' { x = digit - 'A' + 10; }
            if x < 0 { return false; }
            code = if value.len == 4 { code * 256 + x * 17 } else { code * 16 + x };
        }
    } else {
        let colors: i64[17] = [0, 16777215, 16711680, 32768, 255, 8421504, 8421504, 16776960, 16753920,
            8388736, 32896, 128, 65535, 16711935, 65280, 12632256, 8388608];
        for name, i in ["black", "white", "red", "green", "blue", "gray", "grey", "yellow", "orange", "purple",
                        "teal", "navy", "cyan", "magenta", "lime", "silver", "maroon"] {
            if name == value { code = colors[i]; }
        }
    }
    if code < 0 { return false; }
    ink.active = true;
    ink.r = code >> 16;
    ink.g = (code >> 8) & 255;
    ink.b = code & 255;
    return true;
}

fn scalar(s: const u8[:], fallback: f64) -> f64 {
    if s.len == 0 { return fallback; }
    let v = if ends_with(s, "px") { s[..s.len - 2] } else { s };
    let n, ok = fmt::parse_f64(trim(v));
    return if ok && is_finite(n) && n >= -100000.0 && n <= 100000.0 { n } else { -1e9 };
}

fn attr(s: const u8[:], name: const u8[:], fallback: f64 = 0.0) -> f64 {
    return scalar(office::attribute(s, name), fallback);
}

fn separators(s: const u8[:], pos: i64&) {
    while pos < s.len && (xml::is_ws(s[pos]) || s[pos] == ',') { pos++; }
}

fn coordinate(s: const u8[:], pos: i64&) -> f64 {
    separators(s, pos);
    let first = pos;
    if pos < s.len && contains("+-", s[pos]) { pos++; }
    while pos < s.len && ((s[pos] >= '0' && s[pos] <= '9') || s[pos] == '.') { pos++; }
    return scalar(s[first..pos], -1e9);
}

fn init(img: Image&, attrs: const u8[:]) -> bool {
    let viewport = office::attribute(attrs, "viewBox");
    var left = 0.0;
    var top = 0.0;
    var w = 0.0;
    var h = 0.0;
    if viewport.len > 0 {
        var pos = 0;
        left = coordinate(viewport, pos); top = coordinate(viewport, pos);
        w = coordinate(viewport, pos); h = coordinate(viewport, pos);
        separators(viewport, pos);
        if left < -100000.0 || top < -100000.0 || w < 0.01 || h < 0.01 || pos != viewport.len { return false; }
    }
    let width = attr(attrs, "width", w);
    let height = attr(attrs, "height", h);
    if width < 1.0 || height < 1.0 || width > 4096.0 || height > 4096.0 { return false; }
    img.width = round(width) as i64;
    img.height = round(height) as i64;
    if img.width * img.height > 8000000 { return false; }
    if w > 0.0 {
        img.scale = min(width / w, height / h);
        img.x = (width - w * img.scale) * 0.5 - left * img.scale;
        img.y = (height - h * img.scale) * 0.5 - top * img.scale;
    }
    img.pixels.resize((img.width * 4 + 1) * img.height, 0);
    return true;
}

fn pixel(image: Image&, x: i64, y: i64, color: Color, opacity: f64) {
    if opacity <= 0.0 { return; }
    let at = y * (image.width * 4 + 1) + x * 4 + 1;
    let back = (1.0 - opacity) * image.pixels[at + 3] / 255.0;
    let alpha = back + opacity;
    let rgb: i64[3] = [color.r, color.g, color.b];
    for i in 3 {
        let value = (rgb[i] * opacity + image.pixels[at + i] * back) / alpha;
        image.pixels[at + i] = clamp(round(value), 0.0, 255.0) as u8;
    }
    image.pixels[at + 3] = clamp(round(alpha * 255.0), 0.0, 255.0) as u8;
}

fn stroke(img: Image&, a: Point, b: Point, brush: Brush) -> bool {
    let dx = b.x - a.x;
    let dy = b.y - a.y;
    let length = dx * dx + dy * dy;
    let radius = brush.thickness * img.scale / 2.0;
    let x0 = clamp(floor(min(a.x, b.x) - radius - 1.0) as i64, 0, img.width);
    let x1 = clamp(ceil(max(a.x, b.x) + radius + 1.0) as i64, 0, img.width);
    let y0 = clamp(floor(min(a.y, b.y) - radius - 1.0) as i64, 0, img.height);
    let y1 = clamp(ceil(max(a.y, b.y) + radius + 1.0) as i64, 0, img.height);
    img.budget -= (x1 - x0) * (y1 - y0);
    if img.budget < 0 { return false; }
    for y in y0..y1 {
        for x in x0..x1 {
            let u = x + 0.5 - a.x;
            let v = y + 0.5 - a.y;
            let t = if length > 0.0 { clamp((u * dx + v * dy) / length, 0.0, 1.0) } else { 0.0 };
            let q = u - dx * t;
            let r = v - dy * t;
            let coverage = clamp(radius + 0.5 - sqrt(q * q + r * r), 0.0, 1.0);
            if coverage > 0.0 { pixel(img, x, y, brush.stroke, coverage * brush.opacity); }
        }
    }
    return true;
}

fn fill(img: Image&, points: const Point[:], brush: Brush) -> bool {
    var crossing: f64[>..] = [];
    img.budget -= img.height * points.len;
    if img.budget < 0 { return false; }
    for y in img.height {
        crossing.clear();
        let scan = y + 0.5;
        var a = points[points.len - 1];
        for b in points {
            if (a.y > scan) != (b.y > scan) { crossing.push(a.x + (scan - a.y) * (b.x - a.x) / (b.y - a.y)); }
            a = b;
        }
        sort(crossing[..]) { left, right => left < right }
        for i in crossing.len / 2 {
            let first = clamp(ceil(crossing[2 * i] - 0.5) as i64, 0, img.width);
            let end = clamp(ceil(crossing[2 * i + 1] - 0.5) as i64, 0, img.width);
            img.budget -= end - first;
            if img.budget < 0 { return false; }
            for x in first..end { pixel(img, x, y, brush.fill, brush.opacity); }
        }
    }
    return true;
}

fn path(src: const u8[:], coords: bool, points: Point[>..]&, close: bool&) -> bool {
    var pos = 0;
    var op: u8 = if coords { 'L' } else { 0 };
    var x = 0.0; var y = 0.0;
    loop {
        separators(src, pos);
        if pos == src.len { break; }
        if !coords && contains("MLHVZmlhvz", src[pos]) {
            op = src[pos]; pos++;
            if op == 'Z' || op == 'z' { close = true; separators(src, pos); return pos == src.len && points.len > 1; }
            if (op == 'M' || op == 'm') && points.len > 0 { return false; }
        }
        if op == 0 || (!coords && points.len == 0 && op != 'M' && op != 'm') || points.len >= 8192 { return false; }
        if op != 'V' && op != 'v' {
            let value = coordinate(src, pos);
            if value < -100000.0 { return false; }
            x = if op >= 'a' { x + value } else { value };
        }
        if op != 'H' && op != 'h' {
            let value = coordinate(src, pos);
            if value < -100000.0 { return false; }
            y = if op >= 'a' { y + value } else { value };
        }
        points.push(Point { x: x, y: y });
        if op == 'M' { op = 'L'; } else if op == 'm' { op = 'l'; }
    }
    return points.len >= 2;
}

fn shape(img: Image&, tag: const u8[:], attrs: const u8[:], brush: Brush) -> bool {
    var points: Point[>..] = [];
    var closed = false;
    if tag == "path" || tag == "polyline" || tag == "polygon" {
        closed = tag == "polygon";
        let key = if tag == "path" { "d" } else { "points" };
        if !path(office::attribute(attrs, key), tag != "path", points, closed) { return false; }
    } else if tag == "line" {
        points.push(Point { x: attr(attrs, "x1"), y: attr(attrs, "y1") });
        points.push(Point { x: attr(attrs, "x2"), y: attr(attrs, "y2") });
    } else if tag == "rect" {
        let x = attr(attrs, "x");
        let y = attr(attrs, "y");
        let w = attr(attrs, "width");
        let h = attr(attrs, "height");
        if w <= 0.0 || h <= 0.0 { return false; }
        points.push(Point { x: x, y: y });
        points.push(Point { x: x + w, y: y });
        points.push(Point { x: x + w, y: y + h });
        points.push(Point { x: x, y: y + h });
        closed = true;
    } else if tag == "circle" || tag == "ellipse" {
        let x = attr(attrs, "cx");
        let y = attr(attrs, "cy");
        let rx = attr(attrs, if tag == "circle" { "r" } else { "rx" });
        let ry = attr(attrs, if tag == "circle" { "r" } else { "ry" });
        if rx <= 0.0 || ry <= 0.0 { return false; }
        for i in 128 {
            let t = 6.283185307179586 * i / 128.0;
            points.push(Point { x: x + rx * cos(t), y: y + ry * sin(t) });
        }
        closed = true;
    } else { return false; }
    for i in points.len {
        if points[i].x < -200000.0 || points[i].x > 200000.0 || points[i].y < -200000.0 || points[i].y > 200000.0 { return false; }
        points[i].x = points[i].x * img.scale + img.x;
        points[i].y = points[i].y * img.scale + img.y;
    }
    if brush.fill.active && points.len >= 3 && !fill(img, points, brush) { return false; }
    if brush.stroke.active && brush.thickness > 0.0 {
        for i in 1..points.len { if !stroke(img, points[i - 1], points[i], brush) { return false; } }
        if closed && !stroke(img, points[points.len - 1], points[0], brush) { return false; }
    }
    return true;
}

fn presentation(attrs: const u8[:], paint: Brush&) -> bool {
    var pos = 0;
    var key: u8[>..] = [];
    var val: u8[>..] = [];
    var keys: u8[>..] = [];
    let allowed = " xmlns width height viewBox x y x1 y1 x2 y2 cx cy r rx ry d points fill stroke stroke-width opacity stroke-linecap stroke-linejoin ";
    while xml::next_attr(attrs, pos, key, val) {
        let test = str(" ", key[..], " ");
        if find(allowed, test[..]) < 0 || find(keys[..], test[..]) >= 0 || find(val[..], "url(") >= 0 { return false; }
        keys.append(test[..]);
        if key[..] == "fill" && !colour(val, paint.fill) { return false; }
        if key[..] == "stroke" && !colour(val, paint.stroke) { return false; }
        if key[..] == "stroke-width" { paint.thickness = scalar(val, 1.0); }
        if key[..] == "opacity" { paint.opacity *= scalar(val, 1.0); }
    }
    return pos == attrs.len && paint.opacity >= 0.0 && paint.opacity <= 1.0 && paint.thickness >= 0.0 && paint.thickness <= 4096.0;
}

fn render(svg: const u8[:], out: u8[>..]&, width: i64&, height: i64&) -> bool {
    if svg.len == 0 || svg.len > 65536 || office::length(svg) < 0 || find(svg, "<!DOCTYPE") >= 0 || find(svg, "<!ENTITY") >= 0 { return false; }
    var img = Image { .. };
    var parser = xml::parser_new(svg);
    var stack = office::Nest { .. };
    var brushes: Brush[..32] = [];
    var elements = 0;
    loop {
        let tok = xml::next_token(parser);
        if !office::check(stack, svg, tok) { return false; }
        if tok.kind == xml::TOK_EOF { break; }
        let name = svg[tok.name_start..tok.name_start + tok.name_len];
        let attrs = svg[tok.data_start..tok.data_start + tok.data_len];
        if tok.kind == xml::TOK_END_ELEM {
            if brushes.len == 0 { return false; }
            brushes.pop();
        } else if tok.kind == xml::TOK_START_ELEM || tok.kind == xml::TOK_SELF_CLOSE {
            if brushes.len >= 32 || elements >= 2048 { return false; }
            var ink = if brushes.len > 0 { brushes[brushes.len - 1] } else { Brush { .. } };
            if !presentation(attrs, ink) { return false; }
            if elements == 0 {
                if name != "svg" || !init(img, attrs) { return false; }
            } else if name != "g" && name != "title" && name != "desc" && !shape(img, name, attrs, ink) { return false; }
            if tok.kind == xml::TOK_START_ELEM { brushes.push(ink); }
            elements++;
        } else if tok.kind == xml::TOK_TEXT && trim(attrs).len > 0 {
            if stack.names.len == 0 { return false; }
            let parent = stack.names[stack.names.len - 1];
            let tag = svg[parent.name_start..parent.name_start + parent.name_len];
            if tag != "title" && tag != "desc" { return false; }
        } else if tok.kind == xml::TOK_CDATA { return false; }
    }
    width = img.width;
    height = img.height;
    return elements > 0 && png(img, out);
}

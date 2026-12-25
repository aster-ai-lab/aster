import std;
import os;
import json;
import aster_office;

fn main() {
    var src: u8[>..] = [];
    var dest: u8[>..] = [];
    arg(1, src);
    arg(2, dest);
    var input: u8[>..] = [];
    if !read_file(src, input) || input.len > opc::MAX_FILE { exit(2); }
    if arg_count() >= 4 {
        var kind: u8[>..] = [];
        var path: u8[>..] = [];
        arg(3, kind);
        if arg_count() > 4 { arg(4, path); }
        var output: u8[>..] = [];
        if !office::read(input, kind, path, 200, output) { exit(5); }
        print("{", output[..], "}");
        return;
    }
    if input.len > 1048576 { exit(2); }
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let root, err = json::parse(input, nodes, data);
    var file: u8[>..] = [];
    let kind = office::text(root, "kind");
    if err.len > 0 { exit(2); }
    if kind == "png" {
        var width = 0;
        var height = 0;
        if !raster::render(office::text(root, "svg"), file, width, height) || !write_file(dest, file) { exit(3); }
        print(width, "x", height);
        return;
    }
    if kind == "pptx" {
        if !office::pptx(json::member(root, "slides"), file) { exit(3); }
    } else if kind == "xlsx" {
        if !office::xlsx(json::member(root, "sheets"), file) { exit(3); }
    } else if kind != "docx" || !office::docx(json::member(root, "blocks"), file) { exit(3); }
    var book = opc::Book { .. };
    if !opc::open(file, book) || !write_file(dest, file) { exit(4); }
    print("OK ", kind, " ", file.len);
}

import std;
import os;
import sync;
import aster_web;
fn main() {
    var target: u8[>..] = [];
    arg(1, target);
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var raw: u8[>..] = [];
    let status = web::get(target, 15000, token, raw);
    var text: u8[>..] = [];
    web::extract(raw, true, true, text);
    print(status, " ", raw.len, " ", text[..min(text.len, 100)]);
}

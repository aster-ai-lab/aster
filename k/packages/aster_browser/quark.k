namespace browser;
import std;
import json;
import http.client;
import sync;
import time;
import aster_json;
import .local;
import .cdp;

const EDITOR = """
(() => {
  if (location.origin !== "https://kbot.quark.cn") return false
  const node = document.querySelector('.searchBarInput[contenteditable="true"]')
  if (!node || document.querySelector('.answer-common-card .qk-markdown')) return false
  node.click()
  node.focus()
  return document.activeElement === node
})()
""";
const CONTENT = """
(() => {
  if (location.origin !== "https://kbot.quark.cn") return null
  const node = document.querySelector('.searchBarInput[contenteditable="true"]')
  return node && document.activeElement === node ? node.innerText : null
})()
""";
const ANSWER = """
(() => {
  if (location.origin !== "https://kbot.quark.cn") return null
  const cards = [...document.querySelectorAll(".answer-common-card .qk-markdown")]
      .filter(node => node.offsetWidth > 0 && node.offsetHeight > 0)
  if (!cards.length) return {count: 0}
  if (cards.length !== 1) return null
  return {count: 1, text: cards[0].innerText,
          complete: cards[0].classList.contains("qk-markdown-complete")}
})()
""";

fn inspect_answer(packet: const u8[:], out: u8[>..]&) -> i64 {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let snapshot, err = json::parse(packet, nodes, buf);
    if err.len > 0 || !value::is_object(snapshot) { return -1; }
    let count = value::number(snapshot, "count", -1);
    if count == 0 && out.len == 0 { return 0; }
    let text, valid = json::as_string(json::member(snapshot, "text"));
    if count != 1 || !valid || text.len > 1048576 || !starts_with(text, out[..]) { return -1; }
    out.append(text[out.len..]);
    if !value::flag(snapshot, "complete") { return 0; }
    return if trim(text).len == 0 { -1 } else { 1 };
}

fn submit(sock: Socket&, page: Page&, prompt: const u8[:]) -> bool {
    var response: u8[>..] = [];
    let attach = str("{\"targetId\":", value::quoted(page.target)[..], ",\"flatten\":true}");
    if !call(sock, page, "Target.attachToTarget", attach, response) ||
        !call(sock, page, "Page.navigate", """{"url":"https://kbot.quark.cn/quarkchat"}""", response) { return false; }
    let ready = min(page.until, time::monotonic_ns() + 15000000000);
    loop {
        if evaluate(sock, page, EDITOR, response) && response[..] == "true" { break; }
        if time::monotonic_ns() >= ready || sync::cancel_token_wait_done(page.token, 200) { return false; }
    }
    let expected = value::quoted(prompt);
    let params = str("{\"text\":", expected[..], "}");
    if !call(sock, page, "Input.insertText", params, response) || !evaluate(sock, page, CONTENT, response) ||
        response[..] != expected[..] { return false; }
    return call(sock, page, "Input.dispatchKeyEvent",
            """{"type":"rawKeyDown","key":"Enter","code":"Enter","windowsVirtualKeyCode":13,"text":"\r"}""", response) &&
        call(sock, page, "Input.dispatchKeyEvent",
            """{"type":"keyUp","key":"Enter","code":"Enter","windowsVirtualKeyCode":13}""", response);
}

fn quark(endpoint: const u8[:], prompt: const u8[:], token: sync::CancelToken, until: i64, out: u8[>..]&) -> bool {
    if prompt.len == 0 || prompt.len > 1048576 || out.len > 0 { return false; }
    var url = http::ParsedUrl { .. };
    if !discover(endpoint, token, until, url) { return false; }
    var sock = Socket { .. };
    defer socket_close(sock);
    if !socket_open(sock, url, token, until) { return false; }
    var page = Page { token: token, until: until, .. };
    let ok = generate(sock, page, prompt, out);
    close_target(sock, page);
    return ok && !sync::cancel_token_is_canceled(token);
}

fn generate(sock: Socket&, page: Page&, prompt: const u8[:], out: u8[>..]&) -> bool {
    var data: u8[>..] = [];
    if !call(sock, page, "Target.createTarget", """{"url":"about:blank","newWindow":true,"background":false}""", data) ||
        !submit(sock, page, prompt) { return false; }
    var result: u8[>..] = [];
    while time::monotonic_ns() < page.until && !sync::cancel_token_is_canceled(page.token) {
        if !evaluate(sock, page, ANSWER, data) { return false; }
        let step = inspect_answer(data, result);
        if step < 0 { return false; }
        if step == 1 { out.append(result[..]); return true; }
        if sync::cancel_token_wait_done(page.token, 200) { return false; }
    }
    return false;
}

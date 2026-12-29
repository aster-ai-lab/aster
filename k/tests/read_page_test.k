import channel;
import aster_core;
import os;
import std;
import json;
import sync;

fn test_durable_read_failures_keep_member_path_and_bounded_cause() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-read-", dir));
    defer { os::remove_dir_all(dir); }
    var root: u8[>..] = [];
    assert(realpath(dir, root));
    var run = agent::Run { owner: 1, session: "read", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root[..]);
    assert(write_file(config::join_path(root, "first"), "good"));
    assert(write_file(config::join_path(root, "last"), "ok"));
    assert(make_dir(config::join_path(root, "directory")));
    assert(write_file(config::join_path(root, "invalid"), "\xff"));
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, issue = json::parse("""{"files":[{"path":"first"},{"path":"missing/file"},{"path":"directory"},{"path":"invalid"},{"path":"last"}]}""", table, decoded);
    assert(issue.len == 0);
    var details: u8[>..] = [];
    var out: u8[>..] = [];
    assert(tools::read_batch(run, args, out, details));
    assert(find(out, "=== missing/file ===\nFailed to read file missing/file: no file found at this exact workspace path.") > 0);
    assert(find(out, "not a regular file") > 0 && find(out, "did not contain valid UTF-8") > 0);
    assert(find(out, "=== last ===") > find(out, "=== invalid ==="));
    assert(find(details, "\"successful_files\":2,\"failed_files\":3") > 0);
    assert(find(details, "\"source_anchors\":[\"first\",\"last\"]") > 0);
    var message: u8[>..] = [];
    tools::read_failure("large", 1, 16777217, message);
    assert(find(message, "too large") > 0 && find(message, "limit is 16777216") > 0);
}

fn test_malformed_batch_returns_an_actionable_schema_error_without_effects() {
    var run = agent::Run { owner: 1, session: "read", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    for wire in ["""{"files":[]}""", """{"files":[{}]}""", """{"files":[{"path":"x","extra":1}]}""",
            """{"files":"a"}""", """{"files":[{"path":"x"}],"file_path":"x"}"""] {
        var table: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let args, issue = json::parse(wire, table, decoded);
        assert(issue.len == 0);
        var out: u8[>..] = [];
        var details: u8[>..] = [];
        assert(!tools::read_batch(run, args, out, details));
        assert(starts_with(out, "Invalid arguments for tool 'read':") && details.len == 0);
    }
    assert(effects::result_code("read", false, false, false, -1) == 1);
    assert(effects::result_code("read", true, false, false, -1) == 0);
    assert(effects::result_code("read", false, true, false, -1) == -1);
    assert(effects::result_code("bash", false, false, false, -1) == -1);
    assert(effects::result_code("bash", false, false, true, 137) == 137);
}

fn test_single_read_accepts_empty_compat_batch_field() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-read-single-", dir));
    defer { os::remove_dir_all(dir); }
    var root: u8[>..] = [];
    assert(realpath(dir, root));
    var run = agent::Run { owner: 1, session: "read", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root[..]);
    assert(write_file(config::join_path(root, "notes"), "first line\n"));
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, issue = json::parse("""{"file_path":"notes","files":[]}""", table, decoded);
    assert(issue.len == 0);
    var out: u8[>..] = [];
    var details: u8[>..] = [];
    var photos = images::Batch { .. };
    assert(tools::read_text(run, args, false, out, root[..], photos, details));
    assert(find(out, "first line") > 0);
}

fn test_read_receipt_has_actual_counts_and_no_hidden_suffix() {
    let input = "a\r\n一二\r\nsensitive\r\n";
    for offset in 4 {
        var page = readpage::Page { .. };
        var err: u8[>..] = [];
        let r = readpage::Range { offset: offset, limit: 1, explicit: true, .. };
        assert(readpage::numbered(input, r, page, err, false));
        var details: u8[>..] = [];
        readpage::describe("folder/\"中文.txt", input, r, 1, page, details);
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let item, issue = json::parse(details, nodes, buf);
        assert(issue.len == 0 && find(details, "sensitive") < 0);
        let window = json::member(item, "range");
        assert(value::number(window, "offset", -1) == offset);
        assert(value::number(window, "returned_lines", -1) == (if offset == 3 { 0 } else { 1 }));
        assert(value::flag(window, "eof") == (offset >= 2));
        if offset < 2 { assert(value::number(window, "next_offset") == offset + 1); }
        if offset == 2 { assert(value::text(window, "final_line_ending") == "CRLF"); }
        if offset >= 2 { assert(value::number(window, "total_lines") == 3); }
    }
}

fn test_read_budget_counts_input_lines_only() {
    var page = readpage::Page { .. };
    var err: u8[>..] = [];
    let r = readpage::Range { .. };
    let input = "0123456789\n0123456789\n0123456789\n0123456789\n";
    assert(readpage::numbered(input, r, page, err, false, 280));
    assert(page.more && page.ends.len == 1 && page.discarded_lines == 3);
    assert(find(page.text, "offset=1") > 0);
    var details: u8[>..] = [];
    readpage::describe("numbers", input, r, 3000, page, details);
    assert(find(details, "\"budget_clamped\":true") > 0);
    assert(find(details, "\"limit_clamped\":true") > 0);
    assert(find(details, "\"discarded_items\":3") > 0);
}

fn test_read_page_addresses_bytes_within_first_line_and_utf8() {
    let input = "跳过\r\n一二三\r\ntail\r\n";
    for skip in 11 {
        var page = readpage::Page { .. };
        var err: u8[>..] = [];
        let ok = readpage::numbered(input, readpage::Range { offset: 1, skip: skip, .. }, page, err, false);
        assert(ok == (skip % 3 == 0));
        if ok {
            assert(page.ends.len == 2);
            assert(starts_with(page.text, str("     2\t", "一二三"[skip..], "\n     3\ttail\n")[..]));
            assert(find(page.text, "CRLF") != -1);
        }
    }
    var text: u8[>..] = [];
    for _ in 1000 { text.append("汉"); }
    var first = readpage::Page { .. };
    var error: u8[>..] = [];
    assert(readpage::numbered(text, readpage::Range { .. }, first, error, false));
    assert(find(first.text, "byte_offset=1998") > 0);
    var second = readpage::Page { .. };
    assert(readpage::numbered(text, readpage::Range { skip: 1998, .. }, second, error, false));
    assert(find(second.text, "truncated") < 0 && find(second.text, "no final newline") >= 0);
}

fn test_batch_budget_has_progress_and_reusable_tail() {
    var items: readpage::Item[>..] = [];
    items.push(readpage::Item { file: "part-one", window: readpage::Range { limit: 50, explicit: true, .. } });
    items.push(readpage::Item { file: "part-two", .. });
    var raw: u8[>..] = [];
    for _ in 60 { raw.append("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n"); }
    for size in [1024,1200,1500,1650] {
        var page = readpage::Page { .. };
        var error: u8[>..] = [];
        var text: u8[>..] = [];
        assert(readpage::numbered(raw, items[0].window, page, error, true, size));
        assert(readpage::append_segment(text, items, 0, page, size) == 0);
        assert(page.included > 0 && page.included < items[0].window.limit);
        assert(find(text, readpage::continuation(items, 0, page.included)[..]) > 0);
        assert(text.len <= size);
        let cursor = find(text[..], "Continue with files=");
        assert(cursor > 0);
        let rest = text[cursor + "Continue with files=".len..];
        assert(ends_with(rest, "].)"));
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let list, issue = json::parse(rest[..rest.len - 2], nodes, buf);
        assert(issue.len == 0);
        guard list else { assert(false); return; }
        var count = 0;
        json::each(list) { item =>
            if count == 0 {
                let next = value::number(item, "offset");
                assert(next > 0 && next + value::number(item, "limit") == 50 && next <= page.ends.len);
                assert(find(text, str(next, "\tAAAA")[..]) >= 0);
            } else { assert(value::text(item, "path") == "part-two"); }
            count++;
        }
        assert(count == 2);
    }
}

fn test_patch_rolls_back_unless_external_edits_have_superseded_it() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-patch-", dir));
    defer { os::remove_dir_all(dir); }
    var workspace: u8[>..] = [];
    assert(realpath(dir, workspace));
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(workspace[..]);
    let first = config::join_path(workspace, "first");
    let second = config::join_path(workspace, "second");
    assert(write_file(first, "one\n") && write_file(second, "two\n"));
    var set = tools::PatchSet { .. };
    var error: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let list, issue = json::parse("""[{"file_path":"first","diff":"@@ -1 +1 @@\n-one\n+1\n"},{"file_path":"second","diff":"@@ -1 +1 @@\n-two\n+2\n"}]""", nodes, buf);
    assert(issue.len == 0);
    guard list else { assert(false); return; }
    json::each(list) { item => assert(tools::stage_patch(run, set, item, error)); }
    assert(set.entries.len == 2);
    assert(write_file(second, "concurrent\n"));
    assert(!tools::publish_patches(run, set, error));
    assert(tools::matches_file(run, set.entries[0], "one\n"));
    assert(write_file(second, "two\n"));
    assert(tools::publish_patches(run, set, error));
    assert(write_file(second, "external\n"));
    assert(!tools::restore_patches(run, set, 2, error));
    assert(tools::matches_file(run, set.entries[0], "one\n"));
    assert(tools::matches_file(run, set.entries[1], "external\n"));
    assert(write_file(second, "two\n"));
    sync::cancel_token_cancel(run.cancel);
    assert(!tools::publish_patches(run, set, error));
    assert(tools::matches_file(run, set.entries[0], "one\n"));
}

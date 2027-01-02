import std;
import json;
import aster_core;

fn patch_case(source: const u8[:], delta: const u8[:], expected: const u8[:], succeeds: bool = true) {
    var out: u8[>..] = [];
    var error: u8[>..] = [];
    let ok = patchtext::apply(source, delta, out, error);
    assert(ok == succeeds && ok == (error.len == 0));
    if ok { assert(out[..] == expected); }
}

fn test_patch_hunks_ranges_and_line_endings() {
    patch_case("a\nb\nc\nd\n", "--- a/name\n+++ b/name\n@@ -1,2 +1,3 @@ comment\n a\n-b\n+x\n+y\n@@ -4 +5 @@\n-d\n+z\n", "a\nx\ny\nc\nz\n");
    patch_case("a\r\nb\r\n", "@@ -1,2 +1,2 @@\n a\n-b\n+x\n", "a\r\nx\r\n");
    patch_case("a", "@@ -1 +1 @@\n-a\n+b\n", "b");
    patch_case("a", "@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n", "b\n");
    patch_case("a\n", "@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n", "b");
    patch_case("", "@@ -0,0 +1 @@\n+first\n", "first\n");
    patch_case("old\n", "@@ -1 +0,0 @@\n-old\n", "");
    patch_case("one\ntwo\n", "@@ -1,0 +2,1 @@\n+middle\n", "one\nmiddle\ntwo\n");
}

fn test_patch_rejects_invalid_and_ambiguous_changes() {
    for diff in ["", "--- a\n+++ b\n", "@@ -1 +1 @@\n-wrong\n+b", "@@ -1 +1 @@\n-a\n+b\n+c",
        "@@ -1 +1 @@\n-a\n", "@@ -1 +1 @@\n a\n@@ -1 +1 @@\n a", "@@ -1 +2 @@\n a",
        "@@ -1 +1 @@\n\\ No newline at end of file\n a", "@@ -1 +1 @@\n a\n\\ No newline at end of file",
        "@@ -1 +1 @@\n-a\n+b\n\nc", "@@ -0 +1 @@\n a", "@@ -999999999999999999999 +1 @@\n a"] {
        patch_case("a\n", diff, "", false);
    }
    patch_case("a\r\nb\n", "@@ -1 +1 @@\n a", "", false);
}

fn test_patch_context_only_hunk_headers() {
    // D6: Unique context-only bare `@@` and section `@@ header` hunks apply cleanly.
    patch_case("import copy\nimport threading\n\ndef run():\n    return 1\n",
        "--- a/segment_manager.py\n+++ b/segment_manager.py\n@@\n import copy\n import threading\n+import bisect\n@@ def run():\n def run():\n-    return 1\n+    return 2\n",
        "import copy\nimport threading\nimport bisect\n\ndef run():\n    return 2\n");
    // Ambiguous or non-matching context-only hunks fail closed.
    patch_case("x\ny\nx\ny\n", "@@\n x\n-y\n+z\n", "", false);
    patch_case("a\nb\n", "@@\n missing\n+c\n", "", false);
    patch_case("a\nb\n", "@@\n+only_add\n", "", false);
}

fn plan_edit(source: const u8[:], raw: const u8[:], expected: const u8[:], changes: i64) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, problem = json::parse(raw, nodes, decoded);
    assert(problem.len == 0);
    var out: u8[>..] = [];
    var error: u8[>..] = [];
    var hits = 0;
    let ok = textops::edit(args, source, out, error, hits);
    assert(ok == (changes > 0) && ok == (error.len == 0));
    if ok { assert(out[..] == expected && changes == hits); }
}

fn test_edit_stages_all_replacements_and_checks_aggregate() {
    plan_edit("a\r\nb\r\na\r\n", """{"edits":[{"old_string":"a\n","new_string":"c\n","replace_all":true},{"old_string":"b","new_string":"d"}],"expected_replacements":3,"max_replacements":3}""", "c\r\nd\r\nc\r\n", 3);
    plan_edit("a\nb", """{"edits":[{"old_string":"a","new_string":"x"},{"old_string":"x","new_string":"y"}]}""", "y\nb", 2);
    for raw in ["""{"old_string":"a","new_string":"b"}""","""{"old_string":"a","new_string":"b","replace_all":true,"max_replacements":1}""",
        """{"old_string":"aa","new_string":"b","expected_replacements":0}""","""{"edits":[]}""",
        """{"edits":[{"old_string":"aa","new_string":"z"},{"old_string":"missing","new_string":""}]}"""] {
        plan_edit("aa", raw, "", 0);
    }
    plan_edit("a\nb\r\n", """{"old_string":"a","new_string":"b"}""", "", 0);
}

fn test_append_preserves_split_newlines_and_detects_duplicate_retry() {
    assert(textops::styled("a\r\nb\r", "\nc\n", true)[..] == "\nc\r\n");
    assert(textops::styled("a\n", "b\r\n", false)[..] == "b\n");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, issue = json::parse("""{"content":"é\n","mode":"append","expected_offset":3}""", nodes, decoded);
    assert(issue.len == 0);
    for before, i in ["a\r\n", "a\r\né\r\n", "a\r\nb\r\n", "a"] {
        var out: u8[>..] = [];
        var error: u8[>..] = [];
        var repeated = false;
        assert(textops::write(args, before, true, out, error, repeated) == (i < 2));
        assert(repeated == (i == 1));
        if i < 2 { assert(out[..] == "a\r\né\r\n"); }
    }
}

import std;
import os;
import json;
import aster_core;
import aster_schema;

fn test_publish_structured_requires_completed_approved_conforming_turn() {
    for flags in 8 {
        assert(policy::publish_structured((flags & 1) != 0, (flags & 2) != 0, (flags & 4) != 0) == (flags == 5));
    }
    let document = """{"type":"object","required":["status"]}""";
    var receipt = output::Receipt { requested: true, .. };
    receipt.answer.append("""{"status":"ok"}""");
    var published: u8[>..] = [];
    output::metadata(document, receipt, "end_turn", published);
    assert(published[..] == ",\"structuredOutput\":{\"status\":\"ok\"}");
    var partial: u8[>..] = [];
    output::metadata(document, receipt, "max_tokens", partial);
    assert(find(partial, "\"structuredOutputError\"") >= 0 && find(partial, "\"status\"") < 0);
    receipt.denied.append("write");
    var denied: u8[>..] = [];
    output::metadata(document, receipt, "end_turn", denied);
    assert(find(denied, "denied: write") >= 0 && find(denied, "\"status\"") < 0);
}

fn test_schema_uses_only_local_embedded_resources_and_valid_types() {
    assert(!schema::supported("true"));
    assert(!schema::supported("""{"$ref":"https://example.invalid/resource"}"""));
    assert(!schema::supported("""{"type":13}"""));
    assert(!schema::supported("""{"properties":{"x":{"type":"invalid"}}}"""));
    assert(!schema::supported("""{"required":["duplicate","duplicate"]}"""));
    assert(!schema::supported("""{"pattern":"["}"""));
    assert(schema::supported("""{"$defs":{"number/0":{"type":"integer"}},"$ref":"#/$defs/number~10"}"""));
    assert(commands::recognized("/goal") && commands::recognized("/tools") && !commands::recognized("/tmp/file"));
}

fn test_extract_structured_from_answer() {
    let rule = """{"type":"object","required":["a"],"properties":{"a":{"type":"string"}},"additionalProperties":false}""";
    var answer: u8[>..] = [];
    assert(!schema::extract(rule, "{} and {\"b\":4}", answer));
    assert(answer.len == 0);
    assert(schema::extract(rule, "first {\"a\":6} then {\"a\":\"x}y\\\"{\"} done.", answer));
    assert(answer[..] == "{\"a\":\"x}y\\\"{\"}");
    var array: u8[>..] = [];
    assert(schema::extract("""{"type":"array","items":{"type":"integer"}}""", "{\"elements\":[1,2,3]}", array));
    assert(array[..] == "[1,2,3]");
    var scalar: u8[>..] = [];
    assert(schema::extract("""{"enum":[1,2,3]}""", "{\"value\":2}", scalar));
    assert(scalar[..] == "2");
    var fenced: u8[>..] = [];
    let ticks: u8[3] = [96, 96, 96];
    assert(schema::extract("""{"type":"null"}""", str(ticks[..], "json\nnull\n", ticks[..]), fenced));
    assert(fenced[..] == "null");
    var none: u8[>..] = [];
    assert(!schema::extract(rule, "{\"a\":\"cut", none));
}

fn test_title_published_once_per_session_and_unchanged_on_reload() {
    assert(titles::validate("""{"session_title":" Read region label "}""")[..] == "Read region label");
    assert(titles::validate("""{"session_title":"two\nlines"}""").len == 0);
    assert(titles::validate("""{"session_title":"hi","other":1}""").len == 0);
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-title-", root));
    defer { os::remove_dir_all(root); }
    var dir: u8[>..] = [];
    assert(store::create(root, root, "title-1", "test/model", dir));
    assert(titles::save(dir, root, "other", "wrong").len == 0);
    assert(titles::save(dir, root, "title-1", "First title")[..] == "First title");
    assert(titles::save(dir, root, "title-1", "Overwritten")[..] == "First title");
    assert(titles::read(dir)[..] == "First title");
}

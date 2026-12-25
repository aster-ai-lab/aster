import std;
import json;
import os;
import aster_core;

fn test_endpoint_environment_requires_trusted_document() {
    let varname = "ASTER_TEST_ENV_ENDPOINT_82C2DEB6";
    var old: u8[>..] = [];
    let existed = env(varname, old);
    assert(setenv(varname, "https://example.invalid/v1/"));
    defer { if existed { setenv(varname, old); } else { unsetenv(varname); } }
    let source = """providers "p" { base_url=env("ASTER_TEST_ENV_ENDPOINT_82C2DEB6") models "m" { baseUrl=env("ASTER_TEST_ENV_ENDPOINT_82C2DEB6") } }""";
    var host = config::Catalog { .. };
    assert(config::parse(source, host, true));
    assert(host.providers[0].url[..] == "https://example.invalid/v1");
    assert(host.models[0].url[..] == "https://example.invalid/v1");
    var repo = config::Catalog { .. };
    assert(!config::parse(source, repo, false));
    assert(repo.providers.len == 0 || repo.providers[0].url.len == 0);
}

fn test_settings_preserve_offsets_and_do_not_expose_source() {
    let source = "// }\ndefault_model = \"conf/org/a\"\r\nproviders \"conf\" {api_key = env(\"UNRESOLVED_CREDENTIAL\") models \"org/a\" {wrong=\"}\"} models \"保留\" {}}\n";
    var doc = provider_file::Document { .. };
    assert(provider_file::scan(source, doc));
    assert(doc.entries.len == 3 && doc.defaults.len == 1);
    var out: u8[>..] = [];
    assert(provider_file::edit(source, doc, "conf", "org/a", out));
    assert(out[..] == "// }\n\r\nproviders \"conf\" {api_key = env(\"UNRESOLVED_CREDENTIAL\")  models \"保留\" {}}\n");
    var cat = config::Catalog { .. };
    assert(config::parse(source, cat, true));
    let entries = provider_file::entries(doc, cat, true);
    assert(find(entries[..], "\"invalidModels\":[\"org/a\"]") > 0);
    assert(find(entries[..], "UNRESOLVED") < 0);
    assert(!provider_file::public_url("https://u:p@example.invalid/v1"));
    assert(!provider_file::public_url("https://example.invalid/token?a=1"));
    assert(!provider_file::public_url("https://example.invalid/#key"));
    assert(provider_file::public_url("https://example.invalid/v1"));
}

fn test_settings_last_declaration_and_ambiguous_declarations() {
    let source = "providers \"one\" {}";
    var doc = provider_file::Document { .. };
    assert(provider_file::scan(source, doc));
    var out: u8[>..] = [];
    assert(provider_file::edit(source, doc, "one", "", out));
    assert(out[..] == "# Aster\n");
    let repeated = "providers \"x\" { models \"a\" {} models \"a\" {} }";
    var duplicate = provider_file::Document { .. };
    assert(provider_file::scan(repeated, duplicate));
    var none: u8[>..] = [];
    assert(!provider_file::edit(repeated, duplicate, "x", "a", none) && none.len == 0);
    assert(!provider_file::edit(repeated, duplicate, "missing", "", none) && none.len == 0);
    var incomplete = provider_file::Document { .. };
    assert(!provider_file::scan("providers \"one\" { models \"foo\" {}", incomplete));
    assert(incomplete.error == 16);
}

fn test_settings_intervals_agree_with_byte_filter() {
    for size in 10 {
        for start in size + 1 {
            for end in size + 1 {
                if !policy::acl_span(size, start, end, false) { continue; }
                for a in size + 1 {
                    for b in size + 1 {
                        if !policy::acl_span(size, a, b, true) { continue; }
                        var retained = 0;
                        var collision = false;
                        for pos in size {
                            let target = start <= pos && pos < end;
                            let other = a <= pos && pos < b;
                            if target && other { collision = true; }
                            if !target && !other { retained++; }
                        }
                        let order = policy::acl_edit_order(start, end, a, b);
                        assert((order < 0) == collision);
                        if !collision { assert(retained == policy::acl_kept(size, end - start, b - a)); }
                    }
                }
            }
        }
    }
}

fn test_overlay_header_and_session_precedence() {
    let base = """providers "anthropic" { protocol="openai" api_key="base" base_url="https://example.invalid/v1/" headers={"X-Base"="a","X-Probe"="b"} session_id_header="X-A" models "x" {} models "y" {} }""";
    let more = """providers "anthropic" { models "x" { apiKey="selected" baseUrl="https://example.invalid/v2/" sessionIdHeader="X-B" headers={"X-Probe"="new", "X-B"="replace"} } }""";
    var cat = config::Catalog { .. };
    assert(config::parse(base, cat, true) && config::parse(more, cat, true));
    assert(cat.providers.len == 1 && cat.models.len == 2);
    let p = config::connection(cat.providers[0], cat.models[0]);
    assert(config::protocol_of(p) == "openai");
    assert(p.key[..] == "selected" && p.url[..] == "https://example.invalid/v2");
    assert(config::request_headers(p, cat.models[0], "session")[..] == "x-base: a\r\nx-probe: new\r\nX-B: session\r\n");
    let other = config::connection(cat.providers[0], cat.models[1]);
    assert(other.key[..] == "base" && other.url[..] == "https://example.invalid/v1");
    assert(config::request_headers(other, cat.models[1], "second")[..] == "x-base: a\r\nx-probe: b\r\nX-A: second\r\n");
    assert(!config::header_name("Host") && !config::header_name("Bad\r\nKey"));
    assert(!config::parse("""providers "bad" { headers={"Content-Length"="1"} }""", cat, true));
}

fn test_switch_effort_fails_without_changing_existing_selection() {
    var selected: u8[..16] = "high";
    var ctrl = config::Control { .. };
    assert(config::add_level(ctrl, "high"));
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let meta, err = json::parse("""{"reasoningEffort":"low"}""", nodes, decoded);
    assert(err.len == 0);
    assert(config::switch_effort(selected, meta, ctrl, "p/m").len > 0);
    assert(selected[..] == "high");
    var unavailable = config::Control { .. };
    var missing: json::Node? = null;
    assert(config::switch_effort(selected, missing, unavailable, "p/m").len == 0 && selected.len == 0);
}

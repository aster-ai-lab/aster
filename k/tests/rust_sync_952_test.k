import std;
import os;
import json;
import aster_core;
import aster_form;

fn make_temp(name: const u8[:]) -> u8[>..] {
    let dir = str("/tmp/aster-sync-952-", name, "-", clock_ns());
    os::make_dir_all(dir);
    return dir;
}

fn test_configured_mcp_names_filters_enabled() {
    var cat = config::Catalog { .. };
    cat.connectors.push(connector::Declaration { name: "docs-mcp", enabled: true, .. });
    cat.connectors.push(connector::Declaration { name: "off-mcp", enabled: false, .. });
    cat.connectors.push(connector::Declaration { name: "code-mcp", enabled: true, .. });
    let out = mcp::configured_names(cat);
    assert(out[..] == """["docs-mcp","code-mcp"]""");
}

fn test_model_state_account_sources_and_deny_imports() {
    var cat = config::Catalog { .. };
    var p1 = config::Provider { .. };
    p1.id.append("custom");
    p1.url.append("https://api.example.test:8443/v1");
    p1.key.append("test-key-value");
    cat.providers.push(p1);
    var m1 = config::Model { provider: 0, .. };
    m1.id.append("m1");
    cat.models.push(m1);

    // Imported quark account
    assert(accounts::quark(cat, "http://127.0.0.1:9222", false));

    let state = config::state(cat, 0);
    assert(find(state[..], "\"credentialSource\":\"configured\"") >= 0);
    assert(find(state[..], "\"serviceHost\":\"api.example.test\"") >= 0);
    assert(find(state[..], "\"description\":\"Logged-in Quark browser\"") >= 0);
    assert(find(state[..], "\"credentialSource\":\"quark\"") >= 0);
    assert(find(state[..], "\"serviceHost\":\"127.0.0.1\"") >= 0);

    // Verify deny_imports suppresses accounts::load
    var cat2 = config::Catalog { deny_imports: true, .. };
    cat2.imports.quark = true;
    cat2.imports.cursor = true;
    accounts::load(cat2);
    assert(cat2.providers.len == 0);
}

fn test_shell_symlink_denial_includes_link_and_target() {
    let base = make_temp("symlink");
    let ws = str(base[..], "/ws");
    let outside = str(base[..], "/outside");
    os::make_dir_all(ws);
    os::make_dir_all(outside);
    let secret = str(outside[..], "/python");
    write_file_atomic(secret, "fake");
    let link = str(ws[..], "/venv-bin");
    // Create symlink ws/venv-bin -> outside
    var out_b: u8[>..] = [];
    var err_b: u8[>..] = [];
    let rc = process::run(str("/bin/ln\0-s\0", outside[..], "\0", link[..], "\0"), ws, "", 5000, 4096, sync::cancel_token_none(), out_b, err_b);
    if rc == 0 {
        var resolved_ws: u8[>..] = [];
        assert(realpath(ws, resolved_ws));
        var sym_link: u8[>..] = [];
        var sym_target: u8[>..] = [];
        assert(boundary::crossing_detail(resolved_ws, "venv-bin/python -V", sym_link, sym_target));
        assert(sym_link[..] == "venv-bin");
        assert(find(sym_target[..], "/outside") >= 0);
        var msg: u8[>..] = [];
        boundary::refusal("bash", true, false, msg, sym_link, sym_target);
        assert(find(msg[..], "workspace symbolic link") >= 0);
        assert(find(msg[..], "python3 -m venv --copies") >= 0);
    }
}

fn test_kimi_automatic_tools_and_read_eof_hints() {
    assert(model::kimi_requires_automatic_tools("k3.1-pro", "https://api.moonshot.cn/v1"));
    assert(model::kimi_requires_automatic_tools("kimi-for-coding", "https://api.example.com/v1"));
    assert(model::kimi_requires_automatic_tools("any-model", "https://api.kimi.com/coding"));
    assert(!model::kimi_requires_automatic_tools("k3.2-flash", "https://api.moonshot.cn/v1"));

    var page = readpage::Page { .. };
    var err: u8[>..] = [];
    let req = readpage::Range { offset: 1, skip: 0, limit: 10, explicit: true };
    assert(readpage::numbered("line1\n", req, page, err, false));
    assert(page.empty);
    assert(find(page.text[..], "No lines remain. Use the content already returned") >= 0);

    var batch_page = readpage::Page { .. };
    assert(readpage::numbered("line1\n", req, batch_page, err, true));
    assert(find(batch_page.text[..], "No lines remain. Continue with another file") >= 0);
}

fn test_form_describe_fields_and_fence() {
    let raw = """{"root":"title","state":{"form":{"name":"","count":1,"ready":false}}}""";
    var spec: u8[>..] = [];
    assert(forms::prepare(raw, spec));
    var fields_json: u8[>..] = [];
    assert(forms::describe_fields(spec, fields_json));
    assert(find(fields_json[..], "\"id\":\"name\"") >= 0);
    assert(find(fields_json[..], "\"id\":\"count\"") >= 0);
    assert(find(fields_json[..], "\"id\":\"ready\"") >= 0);
    assert(find(fields_json[..], "\"type\":\"boolean\"") >= 0);
    assert(find(fields_json[..], "\"type\":\"number\"") >= 0);

    let dir = make_temp("fence");
    let h = effects::fence(dir, "writer.lock");
    assert(h != 0);
    filelock::release(h);
}

fn test_anthropic_forced_tool_thinking_policy() {
    var p = config::Provider { .. };
    p.id.append("anthropic");
    p.protocol.append("anthropic");
    p.url.append("https://api.anthropic.com");
    p.key.append("test-key");

    var m_claude = config::Model { .. };
    m_claude.id.append("claude-sonnet-4-5");
    var r1 = agent::Run { owner: -1, session: "s1", workspace: "/tmp", client_workspace: "/tmp", root: "/tmp", directory: "/tmp", model: m_claude, provider: p, role: "", mode: 0, cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 }, .. };
    let d_claude = structured::directive(r1, "emit", """{"type":"object"}""");
    assert(find(d_claude[..], "\"thinking\":{\"type\":\"disabled\"}") >= 0);

    var m_glm = config::Model { .. };
    m_glm.id.append("glm-5.3");
    var r2 = agent::Run { owner: -1, session: "s2", workspace: "/tmp", client_workspace: "/tmp", root: "/tmp", directory: "/tmp", model: m_glm, provider: p, role: "", mode: 0, cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 }, .. };
    let d_glm = structured::directive(r2, "emit", """{"type":"object"}""");
    assert(find(d_glm[..], "\"thinking\":{\"type\":\"disabled\"}") < 0);

    var m_kimi = config::Model { .. };
    m_kimi.id.append("kimi-for-coding");
    var r3 = agent::Run { owner: -1, session: "s3", workspace: "/tmp", client_workspace: "/tmp", root: "/tmp", directory: "/tmp", model: m_kimi, provider: p, role: "", mode: 0, cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 }, .. };
    var req = http::Request { method: "POST", .. };
    let forced = structured::directive(r3, "emit", """{"type":"object"}""");
    assert(!model::prepare(req, r3, """{"role":"user","content":"hi"}""", false, false, false, "emit json", false, false, forced));
}

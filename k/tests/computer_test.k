import std;
import json;
import aster_core;

fn test_desktop_host_enablement_and_local_authority() {
    for flags in 32 {
        let host = (flags & 1) != 0;
        let opt_in = (flags & 2) != 0;
        let turn = (flags & 4) != 0;
        let interactive = (flags & 8) != 0;
        let review = (flags & 16) != 0;
        let admitted = policy::desktop_capability(host, opt_in, turn, interactive, review);
        assert(admitted == (host && (!opt_in || turn) && interactive && !review));
    }
    let host = tools::HostFeatures { computer: true, local_approval: true, .. };
    assert(find(tools::schemas(false, false, 0, "", host), "text_then_observe") >= 0);
    assert(find(tools::schemas(false, true, 0, "", host), "computer_use") < 0);
    assert(find(tools::schemas(false, false, 1, "", host), "computer_use") < 0);
    assert(!policy::desktop_step(true, true, false, false, true, false));
    assert(!policy::desktop_step(true, true, true, true, true, false));
    assert(!policy::desktop_step(true, true, false, true, true, true));
    assert(policy::desktop_step(true, true, false, true, true, false));
    assert(!policy::desktop_step(true, false, false, false, false, false));
}

fn request_valid(raw: const u8[:], local: bool) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let req, err = json::parse(raw, nodes, decoded);
    return err.len == 0 && desktop::valid(req, local);
}

fn test_desktop_actions_have_a_closed_schema() {
    assert(request_valid("""{"action":"observe"}""", false));
    assert(request_valid("""{"action":"click","x":0.02,"y":1}""", false));
    assert(!request_valid("""{"action":"click","x":-0.02,"y":1}""", true));
    assert(!request_valid("""{"action":"click","x":0.2,"y":1.2}""", true));
    assert(!request_valid("""{"action":"text","text":"a","text":"b"}""", true));
    assert(!request_valid("""{"action":"observe","x":0.2}""", true));
    assert(!request_valid("""{"action":"text_then_observe","text":"Δ"}""", false));
    assert(request_valid("""{"action":"text_then_observe","text":"Δ"}""", true));
    assert(!request_valid("""{"action":"delete"}""", true));
}

fn test_desktop_image_is_ephemeral_and_never_in_the_tool_receipt() {
    var state = desktop::State { .. };
    var out: u8[>..] = [];
    assert(!desktop::response(state, true, """{"ok":true,"png":"eA=="}""", out));
    assert(state.stopped && !state.fresh && state.frame.len == 0);
    out.clear();
    assert(desktop::response(state, true, """{"ok":true,"png":"iVBORw0KGgo="}""", out));
    assert(!state.fresh && state.frame.len != 0 && find(out, "iVBORw") < 0);
    var request: u8[>..] = [];
    desktop::attach(state, request);
    assert(state.frame.len == 0 && state.fresh && find(request, "data:image/png;base64,iVBORw0KGgo=") > 0);
    var later: u8[>..] = [];
    desktop::attach(state, later);
    assert(later.len == 0);
    out.clear();
    assert(!desktop::response(state, false, """{"ok":false,"unconfirmed":true}""", out));
    assert(state.stopped && !state.fresh && find(out, "unconfirmed") >= 0);
}

fn test_model_text_only_modality_requires_explicit_evidence() {
    var cat = config::Catalog { .. };
    let input = """
providers "sample" {
    models "text" { modalities = { input = ["text"], output = ["text"] } }
    models "both" { modalities = { input = ["text", "image"] } }
    models "unknown" {}
}
""";
    assert(config::parse(input, cat, true));
    assert(cat.models.len == 3 && cat.models[0].text_only && !cat.models[1].text_only && !cat.models[2].text_only);
}

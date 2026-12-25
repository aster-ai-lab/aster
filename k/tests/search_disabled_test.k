import std;
import json;
import aster_core;
import aster_web;

fn test_labeled_engine_acl_matches_grouped_form() {
    var cat = config::Catalog { .. };
    assert(config::parse("""search { engine "wiki" { weight = 1.5 } engine "bing" { enabled = false } }""", cat, true));
    assert(cat.headless.engines.len == 2 && cat.headless.engines[0].name[..] == "wiki");
}

fn test_explicit_search_cannot_enable_disabled_browser() {
    var cat = config::Catalog { .. };
    assert(config::parse("""search { engine { google { enabled = false } wiki {} } }""", cat, true));
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, err = json::parse("""{"engines":["g","wiki"]}""", nodes, bytes);
    assert(err.len == 0 && !webtool::browser_request(args, cat.headless));
    var plan: u8[>..] = [];
    var tuning = web::SearchTuning { .. };
    assert(webtool::resolve_search(json::member(args, "engines"), cat.headless, plan, tuning));
    assert(plan[..] == "wiki" && !tuning.configured);
}

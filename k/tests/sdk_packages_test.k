import std;
import os;
import channel;
import json;
import sync;
import aster_core;
import aster_sdk;
import aster_packages;
import .sdk_fixture;

const PACKAGE = """{"schema":"aster.code.package-session-binding.v1","packageId":"contra-sense/handbook","packageVersion":"0.1.0","lifecycleGeneration":7,"generationDigest":"sha256:0202020202020202020202020202020202020202020202020202020202020202","capabilitySnapshotDigest":"sha256:9c28495473fb8f3de1652536a48590d485fe658a562df6f5017f7bd3bbf3bc55","knowledge":{"schema":"agentic.ontology.r0-knowledge-lease-binding.v1","surfaceId":"domain-knowledge","formatVersion":"0.2","contentDigest":"sha256:0101010101010101010101010101010101010101010101010101010101010101","searchSchema":"aster.use.okf-knowledge-search-request.v1","readSchema":"aster.use.okf-knowledge-read-request.v1","citationSchema":"aster.use.okf-knowledge-citation.v1","lifecycleGeneration":7,"generationDigest":"sha256:0202020202020202020202020202020202020202020202020202020202020202"},"limits":{"maxResults":4,"maxDocumentBytes":6144,"maxTotalBytes":6144}}""";
const REQUEST_ID = "sha256:79184c463154d17057447ec2ad03c0f8c352d5f921a6b71d3dabdd6003467b8f";
const CITATION_ID = "sha256:bbff0df3601c2cb7f51c8ea506d9535745b611973873bd14ec6927e42e86f64a";

fn changed(raw: const u8[:], original: const u8[:], other: const u8[:]) -> u8[>..] {
    let at = find(raw, original);
    assert(at >= 0);
    return str(raw[..at], other, raw[at + original.len..]);
}

fn reference_response() -> u8[>..] {
    let citation = str("{\"schema\":\"", packages::CITATION, "\",\"packageId\":\"contra-sense/handbook\",\"packageVersion\":\"0.1.0\",",
        "\"lifecycleGeneration\":7,\"generationDigest\":\"sha256:0202020202020202020202020202020202020202020202020202020202020202\",",
        "\"surfaceId\":\"domain-knowledge\",\"contentDigest\":\"sha256:0101010101010101010101010101010101010101010101010101010101010101\",",
        "\"documentPath\":\"concepts/retry-policy.md\",\"heading\":\"Retry policy\",",
        "\"evidenceIds\":[\"sha256:0303030303030303030303030303030303030303030303030303030303030303\"],\"citationDigest\":\"", CITATION_ID, "\"}");
    let content = "Retry only before an observable side effect.";
    return str("{\"schema\":\"", packages::RESPONSE, "\",\"requestDigest\":\"", REQUEST_ID, "\",\"binding\":", PACKAGE,
        ",\"documents\":[{\"citation\":", citation[..], ",\"sourceDigest\":\"sha256:f9542196ca8e3e6b33033bab0b19925cbc046a311a71244914c29f82c415ce2d\",",
        "\"content\":", value::quoted(content)[..], ",\"byteCount\":", content.len, "}],\"truncated\":false}");
}

thread_fn answer_request(inbox: channel::Channel<packages::Invocation>) {
    while !channel::is_closed(inbox) {
        let call, status = packages::receive(inbox);
        if status == 0 { sleep_ms(1); continue; }
        if status < 0 { return; }
        assert(call.kind == packages::CONTEXT_QUERY && call.session == "package-session");
        assert(find(call.payload, REQUEST_ID) >= 0);
        assert(packages::reply(call, reference_response()));
        return;
    }
}

fn test_sdk_package_digest_response_and_exact_generation() {
    let inbox = packages::open_inbox(2);
    defer channel::release(inbox);
    let endpoint = packages::Endpoint { inbox: inbox, name: "sample", timeout_ms: 5000 };
    var context = packages::Context { .. };
    assert(packages::context(endpoint, PACKAGE, context));
    assert(context.binding[..] == PACKAGE);
    var digest: u8[>..] = [];
    let text = "What is the retry policy?";
    let message = packages::context_request(context.binding, "package-session", text, digest);
    assert(digest[..] == REQUEST_ID && find(message[..], REQUEST_ID) >= 0);
    let response = reference_response();
    var output: u8[>..] = [];
    assert(packages::render_response(response, PACKAGE, digest, output));
    assert(find(output[..], CITATION_ID) >= 0 && ends_with(output[..], "Retry only before an observable side effect."));
    for change in ["Retry only", "Retry policy", "concepts/", REQUEST_ID, CITATION_ID, "0.1.0", "lifecycleGeneration", "evidenceIds"] {
        var denied: u8[>..] = [];
        let invalid = changed(response, change, "other");
        assert(!packages::render_response(invalid, PACKAGE, digest, denied) && denied.len == 0);
    }
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let thread = thread_spawn(answer_request, inbox);
    var contents: u8[>..] = [];
    let ok = packages::query(context, "package-session", text, token, contents);
    channel::close(inbox);
    thread_wait(thread);
    assert(ok && contents[..] == output[..]);
    assert(!packages::ready(context));
}

fn test_sdk_bound_snapshot_requires_host_reinjection() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let empty = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let inbox = packages::open_inbox(1);
    defer channel::release(inbox);
    let endpoint = packages::Endpoint { inbox: inbox, name: "sample", .. };
    var context = packages::Context { .. };
    var drift = packages::Context { .. };
    assert(packages::context(endpoint, PACKAGE, context));
    assert(packages::context(endpoint, changed(PACKAGE, "\"maxResults\":4", "\"maxResults\":3"), drift));
    let other = app.sessions[empty].session;
    assert(sdk::close_session(app, empty));
    assert(sdk::resume_session(app, other, 0, context) < 0);
    let id = sdk::session(app, 0, context);
    assert(id >= 0 && sdk::package_binding(app, id)[..] == PACKAGE);
    let sid = app.sessions[id].session;
    assert(sdk::save(app, id) && sdk::close_session(app, id));
    assert(sdk::resume_session(app, sid) < 0);
    assert(sdk::resume_session(app, sid, 0, drift) < 0);
    let resumed = sdk::resume_session(app, sid, 0, context);
    assert(resumed >= 0 && sdk::current_package_binding(app, resumed)[..] == PACKAGE);
    sdk::close(app);
}

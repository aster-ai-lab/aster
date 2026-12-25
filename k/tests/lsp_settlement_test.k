import std;
import sync;
import aster_core;

fn test_lsp_cached_diagnostics_respect_cancellation() {
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var peer = rpc::Peer { lsp: true, deadline: clock_ns()+15000000000, token: token, .. };
    peer.diagnostics.append("[]");
    sync::cancel_token_cancel(token);
    var result: u8[>..] = [];
    assert(!rpc::reply(peer, -1, result));
    assert(result.len == 0);
}

fn test_lsp_cached_diagnostics_respect_expiry() {
    var peer = rpc::Peer { lsp: true, deadline: 0, token: sync::cancel_token_none(), .. };
    peer.diagnostics.append("[{}]");
    var result: u8[>..] = [];
    assert(!rpc::reply(peer, -1, result));
    assert(result.len == 0);
}

fn test_lsp_fresh_empty_diagnostics_are_a_result() {
    var peer = rpc::Peer { lsp: true, deadline: clock_ns()+15000000000, token: sync::cancel_token_none(), .. };
    peer.diagnostics.append("[]");
    var result: u8[>..] = [];
    assert(rpc::reply(peer, -1, result));
    assert(result[..] == "[]");
}

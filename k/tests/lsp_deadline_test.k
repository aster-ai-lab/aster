import std;
import sync;
import aster_core;

fn test_lsp_query_renews_only_single_file_budget() {
    let start = clock_ns();
    var peer = rpc::Peer { lsp: true, deadline: start+3000000000, token: sync::cancel_token_none(), .. };
    assert(intelligence::begin_query(peer, false));
    assert(peer.deadline == start+3000000000);
    assert(intelligence::begin_query(peer, true));
    assert(peer.deadline >= start+15000000000 && peer.deadline <= clock_ns()+15000000000);
}

fn test_lsp_query_never_revives_cancelled_or_expired_startup() {
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var peer = rpc::Peer { lsp: true, deadline: 0, token: token, .. };
    assert(!intelligence::begin_query(peer, true) && peer.deadline == 0);
    let until = clock_ns()+3000000000;
    peer.deadline = until;
    peer.lsp = false;
    assert(!intelligence::begin_query(peer, true) && peer.deadline == until);
    peer.lsp = true;
    sync::cancel_token_cancel(token);
    assert(!intelligence::begin_query(peer, true) && peer.deadline == until);
}

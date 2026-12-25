import std;
import json;
import aster_core;

fn publish_test_diagnostics(peer: rpc::Peer&, fields: const u8[:]) {
    let frame = str("""{"params":{"uri":"file:///diagnose.ts","diagnostics":[]""", fields, "}}");
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let packet, err = json::parse(frame, nodes, buf);
    assert(err.len == 0);
    assert(rpc::process_event(peer, packet, "textDocument/publishDiagnostics"));
}

fn test_lsp_stale_diagnostics_cannot_replace_current_snapshot() {
    var peer = rpc::Peer { lsp: true, .. };
    peer.document.append("file:///diagnose.ts");
    peer.diagnostics.append("[{}]");
    publish_test_diagnostics(peer, ""","version":0""");
    publish_test_diagnostics(peer, ""","version":2""");
    publish_test_diagnostics(peer, ",\"version\":\"1\"");
    publish_test_diagnostics(peer, ""","version":1.5""");
    assert(peer.diagnostics[..] == "[{}]");
    publish_test_diagnostics(peer, ""","version":1""");
    assert(peer.diagnostics[..] == "[]");
}

fn test_lsp_unversioned_diagnostics_and_null_are_accepted() {
    var peer = rpc::Peer { lsp: true, .. };
    peer.document.append("file:///diagnose.ts");
    publish_test_diagnostics(peer, "");
    assert(peer.diagnostics[..] == "[]");
    peer.diagnostics.clear();
    publish_test_diagnostics(peer, ""","version":null""");
    assert(peer.diagnostics[..] == "[]");
}

// A planning request can be cancelled while the provider is still deciding.
// Direct HTTP peers expect an orderly EOF on cancellation or deadline. The
// standard stream opener issues TCP RST on these two paths before headers.
// Keep certificate verification and all proxy handling in the K standard client.
namespace model;
import std;
import aster_http;
import sync;
import time;
import http.client;
import .retry;

fn open_planning(req: const http::Request&, token: sync::CancelToken, stream: http::Stream&) -> i64 {
    var target = http::ParsedUrl { .. };
    if !http::parse_url(req.url, target) { return -1; }
    var headers: u8[>..] = [];
    if target.is_https || req.use_env_proxy || req.gzip_body {
        return open_once(req, token, stream, headers);
    }
    let deadline = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    return agent_http::direct_post(req, token, stream, false, headers, deadline);
}

namespace model;
import http.client;
import sync;
import aster_http;
import .retry;

fn open_planning(req: const http::Request&, token: sync::CancelToken, stream: agent_http::Stream&) -> i64 {
    var headers: u8[>..] = [];
    return open_once(req, token, stream, headers);
}

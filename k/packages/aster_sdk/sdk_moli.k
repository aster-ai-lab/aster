namespace sdk;
import std;
import sync;
import aster_moli;

fn default_moli_version() -> const u8[:] { return moli::VERSION; }

fn packaged_moli() -> u8[>..] { return moli::packaged(); }

fn moli_runtime_info(options: moli::Options) -> u8[>..] { return moli::info(options); }

fn ensure_moli(options: moli::Options, timeout_ms: i64, token: sync::CancelToken, out: u8[>..]&) -> bool {
    return moli::ensure(options, timeout_ms, token, out);
}

fn render_moli(options: moli::Options, request: moli::Request, token: sync::CancelToken, html: u8[>..]&) -> bool {
    return moli::render_html(options, request, token, html);
}

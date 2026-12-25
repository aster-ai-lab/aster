import std;
import aster_js;

fn test_quickjs_abi() {
    let rt = js::create();
    assert(rt != 0);
    defer js::destroy(rt);
    js::limit_heap(rt, 16777216);
    js::limit_stack(rt, 262144);
    js::allow_blocking(rt, false);
    let ctx = js::create_context(rt);
    assert(ctx != 0);
    defer js::destroy_context(ctx);
    var text: u8[>..] = [];
    var error: u8[>..] = [];
    assert(js::evaluate(ctx, "let x; Promise.resolve('界').then(v=>x=v); 16*2", text, error));
    assert(text[..] == "32" && error.len == 0);
    text.clear();
    assert(js::drain(rt, error));
    assert(js::evaluate(ctx, "[x,typeof std,typeof os,typeof process,typeof require].join(',')", text, error));
    assert(text[..] == "界,undefined,undefined,undefined,undefined");
    text.clear();
    assert(!js::evaluate(ctx, "throw new Error('caught');", text, error));
    assert(text.len == 0 && find(error, "caught") >= 0);
}

// The supported targets are all 64-bit. QuickJS-NG passes JSValue as an
// eight-byte union followed by int64_t. Keep JS references in the worker.
// This package links the VM alone, with no libc modules or module loader.
namespace js;
import std;
import ffi;

struct Value { data: u64, tag: i64 }

extern fn create() -> u64 = "JS_NewRuntime";
extern fn destroy(rt: u64) = "JS_FreeRuntime";
extern fn create_context(rt: u64) -> u64 = "JS_NewContext";
extern fn destroy_context(ctx: u64) = "JS_FreeContext";
extern fn limit_heap(rt: u64, bytes: u64) = "JS_SetMemoryLimit";
extern fn limit_stack(rt: u64, bytes: u64) = "JS_SetMaxStackSize";
extern fn allow_blocking(rt: u64, allowed: bool) = "JS_SetCanBlock";
extern fn eval(ctx: u64, source: const u8&, n: i64, name: const u8&, flags: i32) -> Value = "JS_Eval";
extern fn release(ctx: u64, val: Value) = "JS_FreeValue";
extern fn exception(ctx: u64) -> Value = "JS_GetException";
extern fn string(ctx: u64, len: i64&, val: Value, cesu8: bool) -> u64 = "JS_ToCStringLen2";
extern fn release_string(ctx: u64, s: u64) = "JS_FreeCString";
extern fn job(rt: u64, ctx: u64&) -> i32 = "JS_ExecutePendingJob";

fn text(ctx: u64, val: Value, out: u8[>..]&, limit: i64) -> bool {
    var len = 0;
    let bytes = string(ctx, len, val, false);
    if bytes == 0 { return false; }
    defer release_string(ctx, bytes);
    if len < 0 || len > limit { return false; }
    if len > 0 { out.append(ffi::bytes(bytes, len)); }
    return true;
}

fn report(ctx: u64, error: u8[>..]&) {
    let ex = exception(ctx);
    defer release(ctx, ex);
    if !text(ctx, ex, error, 8192) || error.len == 0 { error.append("JavaScript execution failed"); }
}

fn evaluate(ctx: u64, code: const u8[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    if ctx == 0 || code.len == 0 || code.len > 8388608 || contains(code, 0) { return false; }
    let name = "program.js\0";
    let input = str(code, "\0");
    let val = eval(ctx, input[0], code.len, name[0], 0);
    defer release(ctx, val);
    if val.tag == 6 { report(ctx, error); return false; }
    if !text(ctx, val, out, 8388608) { error.append("Invalid or oversized JavaScript result"); return false; }
    return true;
}

fn drain(rt: u64, error: u8[>..]&) -> bool {
    var ctx: u64 = 0;
    loop {
        let rc = job(rt, ctx);
        if rc == 0 { return true; }
        if rc < 0 {
            if ctx != 0 { report(ctx, error); }
            else { error.append("JavaScript job failed"); }
            return false;
        }
    }
}

extern fn call(ctx: u64, fn_value: Value, receiver: Value, count: i32, argument: const Value&) -> Value = "JS_Call";
extern fn new_string(ctx: u64, data: const u8&, len: i64) -> Value = "JS_NewStringLen";

fn compile(ctx: u64, src: const u8[:], error: u8[>..]&) -> Value {
    if ctx == 0 || src.len == 0 || contains(src, 0) || src.len > 262144 {
        error.append("Invalid JavaScript source");
        return Value { data: 0, tag: 6 };
    }
    let name = "program.js\0";
    let input = str(src, "\0");
    let value = eval(ctx, input[0], src.len, name[0], 0);
    if value.tag == 6 { report(ctx, error); }
    return value;
}

fn send(ctx: u64, driver: Value, message: const u8[:], error: u8[>..]&) -> bool {
    if message.len == 0 || message.len > 8388608 { return false; }
    let data = new_string(ctx, message[0], message.len);
    if data.tag == 6 { report(ctx, error); return false; }
    defer release(ctx, data);
    let result = call(ctx, driver, Value { data: 0, tag: 3 }, 1, data);
    defer release(ctx, result);
    if result.tag == 6 { report(ctx, error); return false; }
    return true;
}

fn poll(ctx: u64, driver: Value, message: u8[>..]&, error: u8[>..]&) -> bool {
    let empty = Value { data: 0, tag: 3 };
    let result = call(ctx, driver, empty, 0, empty);
    defer release(ctx, result);
    if result.tag == 6 { report(ctx, error); return false; }
    if !text(ctx, result, message, 8388608) {
        error.append("Invalid or oversized JavaScript message");
        return false;
    }
    return true;
}

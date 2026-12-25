// WinHTTP owns the asynchronous request after attachment. The last,
// non-reentrant HANDLE_CLOSING callback releases the event, native buffers
// and context. No callback retains a K slice, starts a task or touches the
// caller's stack. All parsing runs on the requesting thread.
namespace win_http;
import std;
import ffi;
import sync;
import time;
import aster_os;

const SEND_COMPLETE = 0x00400000;
const REQUEST_ERROR = 0x00200000;
const HEADERS_AVAILABLE = 0x00020000;
const READ_COMPLETE = 0x00080000;
const HANDLE_CLOSING = 0x00000800;
const BUFFER = 65536;
const PREFIX = 32;
const PAYLOAD = PREFIX + BUFFER;

extern "kernel32" {
    fn CreateEventW(attributes: u64, manual_reset: i32, initial: i32, name: u64) -> u64;
    fn SetEvent(event: u64) -> i32;
}

extern "winhttp" {
    fn WinHttpCloseHandle(handle: u64) -> i32;
    fn WinHttpSetOption(handle: u64, option: u32, data: u64, bytes: u32) -> i32;
    fn WinHttpSetStatusCallback(handle: u64, callback: u64, mask: u32, reserved: u64) -> u64;
}

fn release(context: u64) {
    let event = ffi::load_u64(context);
    if event != 0 { filelock::CloseHandle(event); }
    ffi::free(context);
}

export raw "aster_winhttp_status" fn on_status(handle: u64, context: u64, code: u32, data: u64, size: u32) {
    if context == 0 { return; }
    if code == HANDLE_CLOSING { release(context); return; }
    if code != SEND_COMPLETE && code != HEADERS_AVAILABLE && code != READ_COMPLETE && code != REQUEST_ERROR { return; }
    ffi::store_u32(context + 8, code);
    ffi::store_u32(context + 12, size);
    if code == REQUEST_ERROR && data != 0 && size >= 12 { ffi::store_u32(context + 16, ffi::load_u32(data + 8)); }
    SetEvent(ffi::load_u64(context));
}

fn option(handle: u64, index: u32, value: u32) -> bool {
    let storage = ffi::alloc(4);
    if storage == 0 { return false; }
    defer ffi::free(storage);
    ffi::store_u32(storage, value);
    return WinHttpSetOption(handle, index, storage, 4) != 0;
}

fn attach(request: u64, body: const u8[:], wide_headers: const u8[:]) -> u64 {
    if body.len > 67108864 || wide_headers.len > 262144 { return 0; }
    let context = ffi::alloc(PAYLOAD + body.len + wide_headers.len);
    if context == 0 { return 0; }
    let event = CreateEventW(0, 0, 0, 0);
    ffi::store_u64(context, event);
    ffi::store_u64(context + 8, 0);
    ffi::store_u64(context + 16, 0);
    ffi::store_u64(context + 24, context);
    var attached = false;
    defer { if !attached { release(context); } }
    if event == 0 || (body.len > 0 && !ffi::write_bytes(context + PAYLOAD, body)) ||
        !ffi::write_bytes(context + PAYLOAD + (body.len as u64), wide_headers) ||
        WinHttpSetOption(request, 45, context + 24, 8) == 0 { return 0; }
    let mask: u32 = SEND_COMPLETE | REQUEST_ERROR | HEADERS_AVAILABLE | READ_COMPLETE | HANDLE_CLOSING;
    if WinHttpSetStatusCallback(request, c_fn_ptr(on_status), mask, 0) == duplex::INVALID { return 0; }
    attached = true;
    return context;
}

fn await_status(context: u64, expected: u32, cancel: sync::CancelToken, deadline: i64) -> bool {
    let event = ffi::load_u64(context);
    while !sync::cancel_token_is_canceled(cancel) {
        let left = (deadline - time::monotonic_ns()) / 1000000;
        if left < 1 { return false; }
        let result = duplex::WaitForSingleObject(event, min(20, left) as u32);
        if result == 0 { return ffi::load_u32(context + 8) == expected && !sync::cancel_token_is_canceled(cancel); }
        if result != 258 { return false; }
    }
    return false;
}

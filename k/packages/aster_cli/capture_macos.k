// Audio Queue owns all sample storage. Its callback only sets the ready
// flag for a completed buffer. K reads and requeues it on the owning thread.
namespace mic;
import std;
import ffi;

extern fn AudioQueueNewInput(format: u64, callback: u64, context: u64, loop_ref: u64, mode: u64, flags: u32, queue: u64&) -> i32;
extern fn AudioQueueAllocateBuffer(queue: u64, size: u32, buffer: u64&) -> i32;
extern fn AudioQueueEnqueueBuffer(queue: u64, buffer: u64, count: u32, packets: u64) -> i32;
extern fn AudioQueueStart(queue: u64, timestamp: u64) -> i32;
extern fn AudioQueueDispose(queue: u64, immediate: u8) -> i32;

struct Device {
    queue: u64 = 0,
    state: u64 = 0,
    buffers: u64[4] = [0; 4],
    next: i64 = 0,
}

export raw "aster_k_audio_received" fn received(context: u64, queue: u64, buffer: u64, timestamp: u64, packets: u32, descriptions: u64) {
    if buffer == 0 || context == 0 { return; }
    // AudioQueueBuffer.mUserData at offset 24 on the supported 64-bit ABIs.
    let flag = ffi::load_u64(buffer + 24);
    if flag >= context && flag < context + 32 { ffi::atomic_store_i64(flag, 1); }
}

fn device_start(device: Device&) -> bool {
    // AudioStreamBasicDescription for packed, signed mono PCM16.
    let spec = ffi::alloc(40);
    if spec == 0 { return false; }
    defer ffi::free(spec);
    ffi::store_f64(spec, 16000.0);
    ffi::store_u32(spec + 8, 0x6c70636d);
    ffi::store_u32(spec + 12, 12);
    ffi::store_u32(spec + 16, 2);
    ffi::store_u32(spec + 20, 1);
    ffi::store_u32(spec + 24, 2);
    ffi::store_u32(spec + 28, 1);
    ffi::store_u32(spec + 32, 16);
    ffi::store_u32(spec + 36, 0);
    device.state = ffi::alloc(32);
    if device.state == 0 ||
       AudioQueueNewInput(spec, c_fn_ptr(received), device.state, 0, 0, 0, device.queue) != 0 { return false; }
    for i in 4 {
        let flag = device.state + (i as u64) * 8;
        ffi::atomic_store_i64(flag, 0);
        if AudioQueueAllocateBuffer(device.queue, 3200, device.buffers[i]) != 0 || device.buffers[i] == 0 { return false; }
        ffi::store_u64(device.buffers[i] + 24, flag);
        if AudioQueueEnqueueBuffer(device.queue, device.buffers[i], 0, 0) != 0 { return false; }
    }
    return AudioQueueStart(device.queue, 0) == 0;
}

fn device_read(device: Device&, pcm: u8[>..]&) -> bool {
    let flag = device.state + (device.next as u64) * 8;
    if ffi::atomic_load_i64(flag) == 0 { return true; }
    let buf = device.buffers[device.next];
    let n = ffi::load_u32(buf + 16) as i64;
    if n > 3200 || n % 2 != 0 || !ffi::bytes(ffi::load_u64(buf + 8), n, pcm) { return false; }
    ffi::atomic_store_i64(flag, 0);
    device.next = (device.next + 1) % 4;
    return AudioQueueEnqueueBuffer(device.queue, buf, 0, 0) == 0;
}

fn device_close(device: Device&) {
    // A failed disposal may still have a callback in flight.
    if device.queue != 0 && AudioQueueDispose(device.queue, 1) != 0 { return; }
    if device.state != 0 { ffi::free(device.state); }
    device = Device { .. };
}

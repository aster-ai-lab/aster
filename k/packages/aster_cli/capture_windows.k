// WinMM supplies interleaved signed PCM16 in four native buffers. Poll
// WHDR_DONE before reading bytes, then return the same header to the driver.
namespace mic;
import std;
import ffi;

extern "winmm" {
    fn waveInOpen(handle: u64&, index: u32, spec: u64, callback: u64, instance: u64, flags: u32) -> u32;
    fn waveInPrepareHeader(handle: u64, header: u64, size: u32) -> u32;
    fn waveInUnprepareHeader(handle: u64, header: u64, size: u32) -> u32;
    fn waveInAddBuffer(handle: u64, header: u64, size: u32) -> u32;
    fn waveInStart(handle: u64) -> u32;
    fn waveInReset(handle: u64) -> u32;
    fn waveInClose(handle: u64) -> u32;
}

struct Device {
    handle: u64 = 0,
    memory: u64 = 0,
    prepared: i64 = 0,
    next: i64 = 0,
}

fn device_start(device: Device&) -> bool {
    let spec = ffi::alloc(20);
    if spec == 0 { return false; }
    defer ffi::free(spec);
    // WAVEFORMATEX has two little-endian WORD fields per packed pair.
    ffi::store_u32(spec, 0x00010001);
    ffi::store_u32(spec + 4, 16000);
    ffi::store_u32(spec + 8, 32000);
    ffi::store_u32(spec + 12, 0x00100002);
    ffi::store_u32(spec + 16, 0);
    if waveInOpen(device.handle, 0xffffffff, spec, 0, 0, 0) != 0 { return false; }
    device.memory = ffi::alloc(4 * 3248);
    if device.memory == 0 { return false; }
    for i in 4 {
        let header = device.memory + (i as u64) * 3248;
        for j in 6 { ffi::store_u64(header + (j as u64) * 8, 0); }
        ffi::store_u64(header, header + 48);
        ffi::store_u32(header + 8, 3200);
        if waveInPrepareHeader(device.handle, header, 48) != 0 { return false; }
        device.prepared++;
        if waveInAddBuffer(device.handle, header, 48) != 0 { return false; }
    }
    return waveInStart(device.handle) == 0;
}

fn device_read(device: Device&, pcm: u8[>..]&) -> bool {
    let header = device.memory + (device.next as u64) * 3248;
    if (ffi::load_u32(header + 24) & 1) == 0 { return true; }
    let n = ffi::load_u32(header + 12) as i64;
    if n > 3200 || n % 2 != 0 || !ffi::bytes(header + 48, n, pcm) { return false; }
    device.next = (device.next + 1) % 4;
    ffi::store_u32(header + 12, 0);
    return waveInAddBuffer(device.handle, header, 48) == 0;
}

fn device_close(device: Device&) {
    if device.handle == 0 { return; }
    if waveInReset(device.handle) != 0 { return; }
    for i in device.prepared {
        let header = device.memory + (i as u64) * 3248;
        if waveInUnprepareHeader(device.handle, header, 48) != 0 { return; }
    }
    if waveInClose(device.handle) != 0 { return; }
    if device.memory != 0 { ffi::free(device.memory); }
    device = Device { .. };
}

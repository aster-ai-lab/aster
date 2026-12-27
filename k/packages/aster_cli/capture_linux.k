// Use the system recorder so both glibc and static musl clients work
// without a build-time dependency on any one audio server.
namespace mic;
import std;
import os;
import aster_os;

struct Device {
    child: duplex::Endpoint = duplex::Endpoint { .. },
    running: bool = false,
    choice: i64 = 0,
    started: bool = false,
}

fn device_start(device: Device&) -> bool {
    let recorders = [
        "pw-record\x00--raw\x00--rate\x0016000\x00--channels\x001\x00--format\x00s16\x00-\x00\x00",
        "parec\x00--raw\x00--format=s16le\x00--rate=16000\x00--channels=1\x00\x00",
        "arecord\x00-q\x00-t\x00raw\x00-f\x00S16_LE\x00-c\x001\x00-r\x0016000\x00-\x00\x00",
    ];
    var work: u8[>..] = [];
    if !cwd(work) { return false; }
    while device.choice < recorders.len {
        let name = recorders[device.choice];
        device.choice++;
        if duplex::create(device.child, name, work, environment()) {
            device.running = true;
            return true;
        }
    }
    return false;
}

fn device_read(device: Device&, pcm: u8[>..]&) -> bool {
    let n = duplex::pull(device.child, pcm, 0);
    if n < 0 {
        device_close(device);
        return !device.started && device_start(device);
    }
    if n > 0 { device.started = true; }
    return true;
}

fn device_close(device: Device&) {
    if device.running { duplex::close(device.child); device.running = false; }
}

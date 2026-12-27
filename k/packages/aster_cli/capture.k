// The terminal starts a short-lived helper only after STT acknowledges
// the connection. The transport carries a READY line followed by raw PCM.
namespace mic;
import std;
import os;
import path;
import aster_os;
import .capture_macos;

struct Capture {
    device: Device = Device { .. },
    child: duplex::Endpoint = duplex::Endpoint { .. },
    direct: bool = false,
    running: bool = false,
    ready: bool = false,
    header: u8[..512] = "",
}

fn environment() -> u8[>..] {
    var data = str("ASTER_MIC_RATE=16000\x00");
    for name in ["HOME", "PATH", "USERPROFILE", "SystemRoot", "WINDIR", "TEMP", "TMP", "TMPDIR",
                 "XDG_RUNTIME_DIR", "PULSE_SERVER", "PIPEWIRE_REMOTE", "LANG", "LC_ALL"] {
        var value: u8[>..] = [];
        if env(name, value) { format(data, name, "=", value[..], "\x00"); }
    }
    data.push(0);
    return data;
}

fn helper() -> i32 {
    if arg_count() < 2 { return -1; }
    var name: u8[>..] = [];
    arg(1, name);
    if name[..] != "__mic-capture" { return -1; }
    if arg_count() != 4 || is_tty(1) { return 2; }
    var key: u8[>..] = [];
    var rate: u8[>..] = [];
    arg(2, key);
    arg(3, rate);
    if key[..] != "--rate" || rate[..] != "16000" || !duplex::prepare_output() { return 2; }
    var device = Device { .. };
    defer device_close(device);
    if !device_start(device) {
        duplex::write_stream("ERR Audio input unavailable\n");
        return 1;
    }
    if duplex::write_stream("READY System input\n") != 0 { return 1; }
    var pcm: u8[>..] = [];
    while !is_cancelled() {
        pcm.clear();
        if !device_read(device, pcm) { return 1; }
        if pcm.len == 0 { sleep_ms(5); continue; }
        let status = duplex::write_stream(pcm);
        if status != 0 { return if status == -1 { 0 } else { status }; }
    }
    return 0;
}

fn open(capture: Capture&) -> bool {
    var choice: u8[>..] = [];
    var platform: u8[>..] = [];
    if !host_os(platform) { return false; }
    let configured = env("GROK_VOICE_CAPTURE", choice) && choice.len > 0;
    capture.direct = choice[..] == "inprocess" || (!configured && platform[..] == "linux");
    if capture.direct {
        capture.running = device_start(capture.device);
        if !capture.running { device_close(capture.device); }
        capture.ready = capture.running;
        return capture.running;
    }
    var program: u8[>..] = [];
    var work: u8[>..] = [];
    if !cwd(work) { return false; }
    let external = configured && choice[..] != "subprocess";
    if external {
        if !path::is_abs(choice) || !realpath(choice, program) { return false; }
    } else if !product::executable(program) { return false; }
    let argv = str(program[..], if external { "\x00" } else { "\x00__mic-capture\x00" },
                   "--rate\x0016000\x00\x00");
    capture.running = duplex::create(capture.child, argv, work, environment());
    return capture.running;
}

fn decode(capture: Capture&, input: const u8[:], pcm: u8[>..]&) -> bool {
    var pos = 0;
    while pos < input.len && !capture.ready {
        let c = input[pos];
        pos++;
        if c == '\n' {
            if !starts_with(capture.header, "READY ") || capture.header.len <= 6 { return false; }
            capture.ready = true;
            capture.header.clear();
            break;
        }
        if c < 32 || capture.header.len >= capture.header.cap { return false; }
        capture.header.push(c);
    }
    pcm.append(input[pos..]);
    return true;
}

fn read(capture: Capture&, pcm: u8[>..]&) -> bool {
    if !capture.running { return false; }
    if capture.direct { return device_read(capture.device, pcm); }
    var data: u8[>..] = [];
    let n = duplex::pull(capture.child, data, 0);
    return n >= 0 && decode(capture, data, pcm);
}

fn close(capture: Capture&) {
    if capture.running {
        if capture.direct { device_close(capture.device); }
        else { duplex::close(capture.child); }
    }
    capture = Capture { .. };
}

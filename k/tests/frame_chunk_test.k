import std;
import aster_core.frame_chunk;

fn test_frames_straddle_unicode_and_crlf() {
    let payload = "🌲\r\n\nabc\npartial";
    for width in 1..payload.len + 2 {
        var line: u8[>..] = [];
        var cursor = 0;
        var complete = 0;
        while cursor < payload.len {
            let end = min(cursor + width, payload.len);
            while cursor < end {
                let status = frames::consume(line, payload[..end], cursor);
                assert(status >= 0);
                if status > 0 {
                    if complete == 0 { assert(line[..] == "🌲\r\n"); }
                    if complete == 1 { assert(line[..] == "\n"); }
                    if complete == 2 { assert(line[..] == "abc\n"); }
                    complete++;
                    line.clear();
                }
            }
        }
        assert(complete == 3 && line[..] == "partial");
    }
}

fn test_frames_oversize_before_append() {
    var line: u8[>..] = [];
    line.resize(67108863, 'x');
    var cursor = 0;
    assert(frames::consume(line, "\nx", cursor) == 1 && cursor == 1);
    assert(frames::consume(line, "\nx", cursor) == -1 && cursor == 1 && line.len == 67108864);
}

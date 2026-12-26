namespace resume;
import std;
import os;
import uuid;
import aster_json;
import .sessions;

// Resolve once, before launching ACP. A UUID must never fall back to a title.
fn resolve(target: u8[>..]&, directory: const u8[:], interactive: bool) -> bool {
    let _, id = uuid::parse(target);
    if id || target.len == 0 { return true; }
    var history = sessions::History { .. };
    if !sessions::load(history, directory) {
        write_stderr("Error: Failed to read the local session inventory within its limits.\n");
        return false;
    }
    let original = trim(target[..]);
    var needle = str(original);
    to_lower(needle[..]);
    var count = 0;
    var manual = 0;
    var selected = -1;
    var listing: u8[>..] = [];
    for row, index in history.rows {
        if interactive && row.headless { continue; }
        let title = history.titles[row.title..row.end];
        var key = str(trim(title));
        to_lower(key[..]);
        if key.len == 0 || needle[..] != key[..] { continue; }
        format(listing, "  ", row.id[..], "  ", value::quoted(title)[..], "\n");
        if count == 0 || row.manual { selected = index; }
        if row.manual { manual++; }
        count++;
    }
    if count == 0 {
        let quoted = value::quoted(target);
        write_stderr(str("Error: Session does not exist: no session id or title matched ", quoted[..],
            " for this directory; try \x60aster sessions search ", quoted[..], "\x60\n"));
        return false;
    }
    if count > 1 && manual != 1 {
        write_stderr(str("Error: Multiple sessions match title ", value::quoted(original)[..], ":\n", listing[..],
            "Resume by session id instead: aster --resume <session-id>\n"));
        return false;
    }
    target.clear();
    target.append(history.rows[selected].id[..]);
    write_stderr(str("Resuming session ", target[..], " (matched by title)\n"));
    return true;
}

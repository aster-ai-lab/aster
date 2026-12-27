import std;
import aster_core;

// Every partition of 0..8 bytes into nonempty journal rows, including the
// empty journal. Rejoin a prefix by ordinal with K's actual byte-cut projection.
fn main() {
    var journals = 0;
    var cuts = 0;
    var transitions = 0;
    for total in 0..9 {
        let choices = if total > 0 { 1 << (total - 1) } else { 1 };
        for mask in 0..choices {
            var ends: i64[>..] = [];
            for i in 0..total {
                if i + 1 == total || (mask & (1 << i)) != 0 { ends.push(i + 1); }
            }
            journals++;
            let limit = ends.len + 1;
            for prefix in -1..limit {
                let saved = if prefix > 0 { ends[prefix - 1] } else { prefix };
                var next = if prefix > 0 { prefix } else { 0 };
                for end in ends {
                    if policy::replay_after_cut(end, saved, total) {
                        assert(next < ends.len && ends[next] == end);
                        next++;
                    }
                    transitions++;
                }
                assert(next == ends.len);
                assert(!policy::replay_after_cut(total + 1, saved, total));
                assert(!policy::replay_after_cut(0, saved, total));
                assert(!policy::replay_after_cut(total, -2, total));
                cuts++;
            }
        }
    }
    print(journals, " ", cuts, " ", transitions);
    // Emit the actual production decisions, including invalid inputs. The
    // independent host oracle checks each cell, not just the totals.
    var line: u8[>..] = [];
    for partial in [false, true] {
        for size in [-1, 0, 1, 99999, 100000, 100001] {
            line.push(if policy::index_complete(partial, size) { '1' } else { '0' });
        }
    }
    print(line[..]);
    line.clear();
    for total in 0..9 {
        for saved in -2..(total + 2) {
            for request in 0..(total + 2) {
                for rollback in [false, true] {
                    let cut = policy::recovery_cut(saved, total, request, rollback);
                    line.push((cut + 65) as! u8);
                }
            }
        }
    }
    print(line[..]);
    line.clear();
    for bits in 0..8 {
        let code = policy::command_stop((bits & 1) != 0, (bits & 2) != 0, (bits & 4) != 0);
        line.push((code + 65) as! u8);
    }
    print(line[..]);
    line.clear();
    for shell in [false, true] {
        for code in -4..3 {
            for cancelled in [false, true] {
                line.push(if policy::receipt_cancelled(shell, code, cancelled) { '1' } else { '0' });
            }
        }
    }
    print(line[..]);
    line.clear();
    for mask in 0..1024 {
        for status in [0, 200, 429, 500] {
            for remaining in [-1, 0, 1, 64] {
                for calls in -1..3 {
                    let allow = policy::retry_limited((mask & 1) != 0, (mask & 2) != 0, (mask & 4) != 0,
                        (mask & 8) != 0, (mask & 16) != 0, (mask & 32) != 0, status, remaining,
                        (mask & 64) != 0, calls, (mask & 128) != 0, (mask & 256) != 0, (mask & 512) != 0);
                    line.push(if allow { '1' } else { '0' });
                }
            }
        }
    }
    print(line[..]);
}

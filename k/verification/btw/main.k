import std;
import aster_core;

fn main() {
    for count in [0, 1, 2, 31, 32] {
        for busy in [false, true] {
            for turns in 0..51 {
                let exists = turns > 0 || busy;
                let allow = btw::admitted(count, exists, busy, turns);
                var lane = btw::Lane { turns: turns, .. };
                if allow { btw::record(lane, """{"role":"user","content":"q"}""", "a"); }
                print(count, " ", busy, " ", turns, " ", allow, " ", lane.turns);
            }
        }
    }
}

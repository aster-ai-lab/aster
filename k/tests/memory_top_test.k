import std;
import aster_core;
import aster_vec;

fn test_memory_top_matches_full_rank_at_every_limit() {
    var c = avec::Collection { .. };
    for i in 257 {
        var doc = avec::Document { active: true, .. };
        doc.id.append(str("record-", (i * 173) % 257));
        c.docs.push(doc);
    }
    for variant in 5 {
        var all: memory::Channel[>..] = [];
        for i in c.docs.len {
            let value = if variant == 0 { 1 } else if variant == 1 { i }
                else if variant == 2 { 257 - i } else if variant == 3 { i % 3 } else { (i * 197) % 31 };
            all.push(memory::Channel { doc: i, score: value as! f32 });
        }
        var expected: memory::Channel[>..] = [];
        for item in all { expected.push(item); }
        sort(expected[..]) { a,b =>
            a.score > b.score || (a.score == b.score && compare(c.docs[a.doc].id, c.docs[b.doc].id) < 0)
        }
        for limit in 1..13 {
            var prefix: memory::Channel[>..] = [];
            for item, i in all {
                memory::offer(c, prefix, item, limit);
                assert(prefix.len == min(i + 1, limit));
            }
            for item, i in prefix {
                assert(item.doc == expected[i].doc && item.score == expected[i].score);
            }
        }
    }
}
